# swurl's design

Decisions and their reasons. Numbers: `RESULTS.md`.

## Where things are

| Piece | Module |
|---|---|
| URLs (curl's leniencies, reference resolution), fields, cookies' syntax | HTTPBytes |
| HTTP/1 heads and bodies; HTTP/2 and HTTP/3 connections; content codings: no I/O in any | HTTPBytes: HTTP1, HTTP2, HTTP3, HTTPPayload |
| WebSockets, their compression, WebTransport over HTTP/3: no I/O either | HTTPBytes: WebSocket, WebSocketDeflate, WebTransport |
| The TLS 1.3 and 1.2 handshakes and records, certificate validation: no I/O | Bytes: BytesTLS |
| QUIC: packets, streams, loss, congestion: no I/O, and no clock but the one it's given | Bytes: BytesQUIC |
| Sockets' addresses, options, and waiting, name lookups, interfaces, DSCP names | Bytes: BytesSockets |
| `-w`'s times (`strftime`) and JSON strings | Bytes: BytesCommandLine (`CTime`), Bytes (`append(jsonEscaping:)`) |
| Connections, resolving, exchanges, redirects, cookies' jar, forms | `SwurlCore` |
| Options, output, `-w`, messages, retries, exit codes | `SwurlCommand` |
| What a fuzzer runs of them | `SwurlFuzzing` |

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
- **`Route` is what makes connections interchangeable**: address, port, what else the user said of where it leads (`ConnectionOptions.Way`: `--interface` and `--local-port`, `--haproxy-protocol`, `--unix-socket`), proxies and who they were told
  is asking, tunnel, and with TLS the name that was verified and by what (`TLSOptions`). Both structures are in it, and are compared, whole: a new member counts by being there, and `ChosenConnectionTests` fails until it's tried, too. Two names at one
  address (`--connect-to`) don't share a TLS connection, nor do `-k` and a checked one, nor two users one tunnel. It matters more since `--next`: commands with different options share a `Client`. Which connection will do is decided in one
  place for both clients (`Hop.isServed`): of several the one used last.
- **A token of Negotiate's is the user's** (`Negotiation`, GSS.framework by `dlopen` at the first need, as `SystemTrust` has Security): made anew for each request, kept as `SecretBytes`, only for the origin asked first (`HopTrust.isFirstOrigin`, whatever `--location-trusted`
  says: with `--delegation` it's theirs to act with) and for the user's own proxy, and for neither by an address. Some servers take it for the whole connection's, so nothing else goes on that (`Connection.isNegotiated`; a tunnel's is part of its route). Why there's none is told with `-v`.
- **`-4`, `-6`, and `--ip-tos` are the connection's, not its `Route`'s** (`ConnectionOptions.Terms`, `Connection.terms`): what was asked for when it was made. curl's rule for a family: a request that names one takes only a connection made for the same, and one that names none takes any. Another
  `--ip-tos` takes another connection, or its packets would ask for what another command wanted (curl does that: libcurl never hears of the option). Sessions and a host's limits don't care, so neither is part of what makes routes equal. (Of several that fit curl takes the oldest, swurl
  the one used last.)
- **The jar is the client's, and who uses it the transfer's** (`TransferOptions.usesCookies`): a command after `--next` that asked for no cookies neither sends nor keeps any. Whether `localhost` is this machine is a question of the hop (`isProxied`), which every call of the jar has to answer: behind any proxy, SOCKS
  too, it isn't, and gets no `Secure` cookie without TLS.
- **Names are resolved in one place** (`Client.resolve`), those a SOCKS proxy is to be given as addresses, too: `Resolver.addresses(lookUp:)` has no default, as what asks the system may say a name that `--doh-url` was to keep from it.
- **A named pipe as a body is waited for by a thread** (BytesSocketsAsync's `NamedPipeWatch`): neither `poll` nor `kevent` hears of its end. The thread only waits, and reads nothing: a request that's redirected or made again before its body was asked for still has all of it. It's made when something has to wait (`Upload.descriptorToWaitFor()`).
- **What the user's own head announces is kept**: with `Transfer-Encoding: chunked` and no body the last chunk goes, or the next request on the connection would be read as a chunk; such a request isn't sent early. An `Expect` that was refused (417) isn't sent again, the user's own neither.
- **`TransferCourse` decides where a transfer goes**, without I/O: the URL, then wherever each response leads, and what changes on the way:
  method, body, credentials, proxy. `Client` only makes the request it says is next.
- **`TransferOptions` are what the user chose, and a `Hop` is what's decided for one request**: proxies, versions, what TLS offers, where the connection leads instead (`--connect-to`, an alternative service). The options stay as they are for the whole transfer, and each
  request has a hop of its own, made from them, so nothing has to be put back after one. (It had to be, for a while: what was forgotten, or asked of the wrong one, were bugs.) Who needs one of these takes the hop, which has no usual value to hide behind. What is known of who's asking
  (`Authentication`, a proxy's nonce among it) is the transfer's and goes along. A connection that's being made goes by its `Route` for TLS.
- **Every hop is compared with the first URL's origin** for credentials, `-b` strings, and a custom `Host`; proxies and `no_proxy` are
  decided for every hop.
- **`Authentication` has two parties, the server and the proxy**, each with what the user allows, what was offered, and what was picked. A
  request whose answer can only be a challenge goes without its body (a probe). What a proxy says to a `CONNECT` is about the proxy
  alone: a 401 there would let it choose how the server is told a password. Another origin or proxy starts without the last one's nonce.
  A proxy gets ten tries at a tunnel: one that calls every nonce stale would go on for ever.
- **An `https://` proxy is TLS in TLS** (`SecureProxy`): the proxy's session is kept beside the connection's own, and the origin's records go through it. Its options are
  its own (`Route.proxyTLS`): `-k`, `-E`, and `--cacert` say nothing about the proxy, whose own are `--proxy-insecure` and so on. Whoever waits for the
  socket asks first whether the outer session still holds bytes, which `poll` can't see.
- **Revocation lists are read with the roots and kept with them** (BytesTLS' `RevocationLists`), until the file is another or has changed; a list's entries are read in place for each question, without an index: one pass over a million of them is cheaper
  than checking the list's signature, which has to come first. `TLSOptions.revocationFile` and `asksStatus` are part of the route, so connections and sessions aren't shared across them. A certificate is
  asked about in curl's order: path, lists, dates, host, status (`--cert-status`), pin.
- **`--proxy-http2` is a third layer between those two** (`ProxyTunnel`): the server's bytes are DATA on one stream of the proxy's HTTP/2, one tunnel to a connection, as in curl. It stands in for `recv` and
  `send`, `errno` included, so that what's above doesn't know. `Connection.proxyTLS` is always the outer TLS and `tls` the inner one, or nil. Whoever waits for room asks `isWaitingForWindow` first: a shut window
  opens by something that's received, not by the socket's room. An upload asks `hasArrived()` before a receive that can wait, since the tunnel may hold what the socket won't tell of again.
- **SOCKS is spoken over a connection before anything else is** (`Connection.passSocks`), and an HTTP proxy may come after it (`--preproxy`).
- **Setting a connection up has a limit, 5 minutes, even when nobody asked for one**: a proxy or a TLS server that says nothing. The socket still
  blocks, and is waited for with `poll` before each `recv`, only until there's a server to ask.
- **Pacing** (`--limit-rate`, `-Y`/`-y`) is asked in the same places as the progress meter, so a transfer without either has neither's cost.
- **macOS is asked about trust only when BytesTLS's own check finds no way to a root** (`SystemTrust`), and only when no roots are named or with `--ca-native`, without fetching anything. Security is
  loaded by `dlopen` then, so that no other launch loads it. A pin (`--pinnedpubkey`) is looked at last, and even with `-k`.
- **What a server's key may be used for is judged as OpenSSL does, and so curl** (BytesTLS' `ServerKeyUsage.asOpenSSL`): by the handshake over TCP and QUIC not at all, and by the verifier, which has to be told the same (`TrustedRoots.judge`), only
  that it's for signatures, encrypting keys, or agreeing on them. Strictly it would have to be for signatures (RFC 8446 §4.4.2.2), and old RSA certificates for `keyEncipherment` alone would be refused, which curl takes with and without `-k`.
  What that costs: if some server still decrypts with that key, and says too much about what it makes of a ciphertext (ROBOT), then whoever asks it in time can sign as the server. BytesTLS' own default is the strict one.
- **What a server showed of itself is gathered for those who ask** (`ServerCertificates`; `TransferOptions.wantsCertificates`: `-v`, and `-w` with `%{certs}`, `%{num_certs}`, `%{ssl_verify_result}`, or `%{json}`), where the chain is judged (`Client.verify`), and told once TLS
  is up or has failed by it (`showCertificates`), since a chain that's refused is the one people want to see. The path to the root comes with a chain from `AcceptedChains` too, which keeps BytesTLS' `VerifiedChain`: numbers into the chain and the store that are there anyway. With `-k` the
  chain is checked after all, without roots and for the number alone, as OpenSSL does. In a session that's gone on with nothing was sent: no certificates are counted, and the server's own is the one from then.
- **The key log is the context's** (`ConnectionContext(keyLog:)`), not an option of TLS: those are compared, and decide which connections and sessions are alike. The library never looks for `SSLKEYLOGFILE`: whoever can set a variable
  for a program would have all its secrets. The command does, as curl, and then it's whoever runs it that asks (`KeyLogFile`: opened with the first line, made for its owner alone, a `write` a line).
- **Why TLS failed is a sentence and not an alert's name**: BytesTLS' `TLSFailure` for what this side found, `TLSAlert.sentence` (Descriptions.swift) for what the server says, with the alert's name after it for who looks it up, over TCP and QUIC alike. Exit codes are curl's.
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
- **`--http3` races QUIC and TCP.** `ProtocolRace` decides (a value that's given the time, tested with an invented clock), `connectHTTP3` does it on one
  thread: QUIC starts; TCP starts when that fails, or after half of `--happy-eyeballs-timeout-ms` (0.1 s, as curl's), and QUIC tries the other
  family's first address at the same moment. TCP that connects wins if no server has answered over QUIC. **An answer holds TCP back but doesn't win**:
  anyone on the way can write a first packet, and what follows may be lost. TCP's connection is kept, without TLS, until QUIC's handshake is
  over, and used if that fails or isn't over a second after the answer (less before a deadline). (curl lets both finish their handshakes; here nothing but `poll` is shared.) A certificate that isn't
  trusted ends it: TCP leads to the same server.
- **UDP that doesn't get through is remembered** (`BlockedDatagrams`, a `ConnectionContext`'s, by host and port, for 5 minutes, 64 at most): when TCP won and nothing had come over QUIC. TCP starts with QUIC then, not 0.1 s later; any word over QUIC clears it. Whether something came is asked only once TLS is up over TCP, and not at all if it fails or is given up, which may take no time
  (`QUICWitness`, which goes with the connection, keeps the attempts' sockets for so long, and nobody waits for them): two round trips more, so a server that's only slower isn't taken for a blocked one. That matters, as in an even race TCP mostly wins, and QUIC would go unused for five minutes.
- **What's sent again is one rule** (`Client.resend`): on a connection that was kept, any method after a reset, or after HTTP/1.1's clean end, as curl. After a clean end of
  HTTP/2 or HTTP/3 only what's idempotent (curl: nothing, exit 16). With `-Z`, a POST on a connection others share isn't sent again. HTTP/3 servers that allow no
  streams: another connection after two round trips and 50 ms, six in all, then exit 95.
- **HTTP/2's header list limit is ignored**, as curl does (`HTTP2ClientOptions.checksServerHeaderListSize`); HTTP/3's isn't.
- `ConnectionRace` is TCP's side, and what connects by TCP alone: it starts what's due and closes what it still has when it goes. One address without a
  deadline is a blocking `connect`, as before.
- **`-Z` is one thread and one kqueue** (`ParallelClient`): every transfer is a state machine (`ParallelTransfer`) over the same `TransferCourse`, `ResponseReader`, and
  `HTTP2State` as the blocking client's. Only making a connection blocks (names, handshakes, certificates), so helper threads do that (`ConnectionMaker`) and wake the loop by `EVFILT_USER`,
  registered when the queue is made: added later, a wake-up before it was lost. Transfers to one HTTP/2 server share a connection up to its limit of streams. curl waits for the first
  transfer to learn whether a server has HTTP/2 even without TLS; swurl doesn't, and remembers which servers have only HTTP/1.1.
- **Who waits for a full host is looked at when that host has a place** (`ParallelClient.didFreePlace`), one of each group alike, not every turn: 10,000 that wait cost nothing. For a client that
  lives long `ParallelLimits` also bounds the connections being made, the idle ones and their age, and the routes remembered as unshared; `-Z` sets none of them.
- **Holding a server back** (`ParallelTransfer.holdBack`, `ParallelClient.goOn(with:)`; `ParallelLimits.bodyWindow`): over HTTP/1.1 the socket isn't read; an HTTP/2 stream's window opens with
  what's consumed (`HTTP2ClientOptions.opensWindowsOnArrival` false), the connection's with what arrives; QUIC keeps the bytes in its ring, and its connection has room for twice 101 streams' windows, because
  credit is given again only once half of it is consumed: 99 that stand still and one that's read must not reach that. What's kept is a window and one receive (256 KB at most).
  - A long body's server is told of less once more would only wait on the path, and small answers behind it: Bytes' `ReceiveWindow`, one for a connection (`HTTP2ClientOptions.windowsFollowPath`,
    `QUICConfiguration.windowsFollowPath`). Each stream begins with all of `bodyWindow`, so a body that fits never waits for credit, and the hold-back threshold is a quarter of that. Once the rate has stood still for three
    round trips, a stream's consumed bytes are withheld until what's outstanding is down to 1.5 times the rate by the least round trip, and 256 KB at least. The next body after a pause begins anew. The loop tells
    HTTP/2's what time it is as its SETTINGS and PINGs go out and as their answers come (`measureRoundTrip(now:)`). The command's connections don't: one transfer has nobody beside it.
- **What a response says of its transfer** (`TransferMetrics`, from `TransferInfo`; `Response.url`, without a user or password, after redirects) is made as it ends; a body read as it comes has it once it's over (`ResponseBody.metrics`). `TransferProgress` is atomic counters that whoever waits looks at; nothing for
  who doesn't ask. JSON is a target of its own (`SwurlJSON`: `decoded(as:)`, `setBody(json:)`), so that the command doesn't link it.
- **`AsyncClient` is that loop on a thread of its own** (`AsyncClientLoop`, a `ParallelSupply`), for tasks. They leave commands in a mailbox (`AsyncClientMailbox`), whose first wakes the queue
  with the lock held, so the queue is still there; the loop says `ParallelNext.wait` when it has none, and is asked again when it's woken (`didWake`). What a task and the loop share is one
  `AsyncRequest`, the commands' argument and the transfer's handler: it's in no table, so nothing can be named after it's gone. Tasks are woken together once the loop has nothing left to do (`willWait`).
  The thread has the loop, not the client: the client's `deinit` leaves *stop*.
- **What an `AsyncClient` adds for programs is text, and checked** (`RequestOptions.setHeader`, `setBearerToken`, `check()`): what would be another header is refused before the request is made, by the calls of the library only; the command sends what its user typed (`customMethod`,
  raw lines in `headers`). Any other method than the four is a `RequestKind.other`: it has a body if there's one, with its length, and only a 303 makes a GET of it. One `hasBody` decides what the head says and what's sent.
- **Cookies are the loop's** (`Client.jar`), and reached by a visit to its thread (`withCookies`), so nobody needs a lock for them. Those of a streamed response are stored before its task has the head, not at the body's end.
- **An error says whether the request may have arrived** (`mayHaveReachedServer`), over all its hops and tries: each try counts from when its head is ready to go, and only the server's own word takes one back (`.unprocessed`: a refused stream, a GOAWAY below its number), and not for early
  data, whose refusal anybody on the way can say. It's stored as the exception (`wasNeverSent`), so an error made anywhere else says "maybe".
- **What a reader has read past what it gave stays with the body** (`BodyReader.rest`): lines first and then the rest loses nothing. `ResponseBody.cancel()` touches only what's behind the request's lock, as another task may be decoding.
- **That thread runs tasks too, if they ask for it** (`AsyncClient.executor`, a `TaskExecutor`; BytesSocketsAsync's `LoopJobs`): right before the loop waits, `willWait` wakes the tasks and does their work, and if they left commands the loop takes them without a wait
  (`hasPassedOver`), but never twice in a row, and tasks have 200 µs at a time: neither those without an end nor those that work for long between two waits keep it from its sockets. A small request then takes the four system calls of a client without tasks, and no thread's waking: half the cycles of a task elsewhere. Jobs are never lost: those left before the thread is there wait, and
  those after its end go to the threads tasks have without it. It's asked for, not the default, since whatever such a task computes holds up every other request.
- **A connection that has died without a word** is doubted, and what may go elsewhere does (`ParallelLimits.silence`: `AsyncClient` has it, the command waits as curl does). `SilenceWatch` decides, a value that's told the time and what's known of the connection; `ParallelSilence.swift` acts.
  - *In doubt*: something is awaited, something that was sent is unacknowledged, and nothing more was acknowledged in the longer of 500 ms and three round trips with four times what they vary by, in which TCP sent twice again (`TCP_CONNECTION_INFO`, BytesSockets' `TransmissionState`), or QUIC's time was up twice in a row.
    A server that thinks isn't doubted: its system acknowledges. So a connection where all is acknowledged isn't looked at again, but pinged after 5 s without a word, and 10 and 20 s later (three times at most: servers close on those that ask too often), over HTTP/2 and QUIC. Once the server has spoken all of that begins again. HTTP/1.1 has no ping: a path that died after the request had
    arrived isn't noticed there. Over HTTP/3 it's the server's program that acknowledges, not its system: one that stalls altogether, for a debugger or a full disk, is doubted, and safe requests go to another connection of the same server.
  - It gets no new requests then, and doesn't count for its host. One other is made at a time, with pauses from 0.5 to 8 s, by a job that no request owns (`connectForNobody`), so its failure ends none. Once there's another, requests that may be made twice (`Client.isSafe`), have no body and no answer yet go there; the rest
    stay until the server speaks or 15 s are over (`.timedOut`, never repeated). If the server speaks, who had waited for the other connection is placed again too (`didRecover`): that one's handshake may hang.
    A request that isn't idempotent isn't made again after its connection was in doubt, however that ends (`ParallelTransfer.wasDoubted`): the server may have had it, and only the answer been lost. Undoubted, a kept connection's reset has it repeated, as curl does. The 15 s are a timer of ours, not `TCP_RXT_CONNDROPTIME`: it's one rule for all three protocols.
- **A connection that nobody needs yet** (`AsyncClient.prepareConnection`; ParallelPreparation.swift) is made by the same kind of job. The first request that comes while it's made waits for it, over HTTP/1.1 too. It's a hint: nobody hears how it went. When the client goes, so do these jobs' handshakes.
- **How long a connection was idle is told by a clock that goes on while the Mac sleeps** (`SessionStore.time`, `CLOCK_MONOTONIC_RAW`), for QUIC's own idle timeout too: the usual one stands still, and after a night "idle for 10 s" would be wrong.
- **For one backend** (`TransferOptions.api`): one connection for everything, so HTTP/2, or HTTP/3 where the backend has it, for the round trip less. `.own` for the UDP socket: one connection has nothing to share, and a datagram from a socket that isn't connected costs 7.6 µs, not 3.6. (Load balancers that choose by addresses send all of a shared socket's connections to one place.) The table is in RESULTS.md, 2026-12-29.
- **A least speed is looked at once a second** (`checkSlowness`), a highest one in every turn of the loop (`isPaced`): `api` has the first for every request. Where silence is watched, an upload's speed is that at which it arrives (`Arrival`: TCP's acknowledged bytes up to the request's last, or the QUIC stream's), not that at which
  the system or QUIC takes it: either may hold all of a small one, and be minutes sending it. The command counts as curl does.
- **A request's time begins when it's asked for** (`AsyncRequest.created`), not when it gets its turn among `maximumCount`: the loop ends those whose time is over in its list (`ParallelSupply.wakeTime`), and `TransferMetrics.queued` says how long it waited.
- **A cancelled task gets nothing more**, though there may be something to read or room to write (`ResponseBody`, `AsyncBody`, WebSockets, WebTransport): with a fast server it would never have to wait, and never hear of it. `close()` is the exception: it waits in a shield, as it's mostly called by tasks that were cancelled, and what was
  sent before has to get there. **Tasks are resumed without a lock**: cancelling one holds its own lock while the handler runs, and resuming it takes that, so a handler that wants ours would wait for ever. Lists of them are BytesWaiting's `WaiterQueue`s of the standard library's `Continuation`s, which can't be copied: they leave the lock as a value, and the compiler sees to it that each is resumed once.
- **What threads share is in a `Mutex`**, state and all, so that the compiler checks it. `ThreadLock` is for what a closure can't say: `AsyncWebTransport` and `AsyncWebSocket` (locked in one function, unlocked in another, or only if it's free), `SharedSocket` and its lines (one lock for both), and `HandshakeAbort` (a connection that its maker goes on using). Each of the `@unchecked` types says why it is.
- **A cancelled request ends where it is** (`ParallelClient.cancel`): it's taken from whatever list it waits in, its stream is reset, or its connection closed; a response that's all there stands,
  but nothing follows it. A connection being made that nobody else waits for is aborted (`HandshakeAbort`), and doesn't count for its host any more, though its thread does until it's done: `getaddrinfo` can't be ended.
  What cancelling does, by where the request is:

  | Where | What happens |
  |---|---|
  | *start* not seen yet, or `upcoming` | never started; answered directly (it isn't in `running`, so not through `end`) |
  | `unplaced`, `waitingForHost`, a QUIC connection's `waiting` | taken out of the list, ended |
  | its connection is being made | ended; if nobody else wants the connection, the attempt is **aborted** (as `HandshakeAbort` does for WebSockets), and gives its host's place back at once |
  | early data with a helper | ended; the helper's connection is closed when it's done. The request may still reach the server after `await` returned: documented |
  | under way on HTTP/2, HTTP/3 | the stream is reset; the others go on |
  | under way on HTTP/1.1 | the connection is closed |
  | ended, `settle` not reached | complete: the result is there. Anything that would go on: cancelled |
  | over | nothing: its number is gone |

  Early data is the case to know: the request may still reach the server after `await` has returned.
- **A streamed body is kept as it was sent, and decoded by its reader** (`ResponseBody`): a receive of zstd can be gigabytes (128 KB of output take 4 bytes). The loop adds what comes to the request's buffer; once a quarter of
  `bodyBufferSize` is there unread it holds the server back, and the reader, who exchanges his buffer for that one, says when to go on. So neither allocates for a piece. Transfers held back count
  neither for `maximumCount` nor, over HTTP/1.1, for their host's connections, and nobody waits for a stream on a QUIC connection where all are (`ParallelClient.didHoldBack`): what they'd keep from
  starting may be what their readers wait for. `maximumPausedCount` bounds them instead, asked when a head comes: a body that's held back later than that isn't refused.
- **`-Z` over HTTP/3** (`ParallelHTTP3`) has up to 100 streams on a QUIC connection. A turn of the loop reads datagrams, hands out events, settles what ended, starts new
  requests, and only then sends once: acknowledgements leave with the requests. Each connection has a time it wants to be woken at (`wakeTime`: losses, pacing, idling) besides its
  socket, and while bodies stream the socket wakes the loop only once a batch is there (`NOTE_LOWAT`). Requests past the server's MAX_STREAMS wait for the connection, or for
  another one if it goes. An idle connection whose server allows nothing for two round trips and 50 ms is closed for them. Before a lost connection's transfers fail, those that need nothing
  more of it end well (`settleBeforeLoss`): a server may close as soon as it has all of an upload, or has sent all of a response that's held to a speed. Bodies take turns, and one held back by `--limit-rate` holds nobody else.
- **Options are `@Shared`**: copy-on-write objects, since each transfer, its course, and its request's writer have a copy. Changing one for a transfer makes that transfer's own copy, so
  only change what differs. The command reads its own options, slow wrappers of the parser's, once for all transfers (`Session.Manners`).
- **Large `~Copyable` structures say `StaysInPlace`** (Bytes): Swift 6.4 calls a nonmutating method on a structure it could load with a copy of all of it, 7 KB for a QUIC connection, for
  every packet. A stored existential makes it address-only. (LESSONS.md, 2026-12-24.)
- **What connections leave for others is a `ConnectionContext`'s**: sessions and address tokens (`SessionStore`), roots and lists with the chains they vouched for (`SharedTrust`), client certificates with
  their keys. A `Client` has one of its own; WebSockets and WebTransport have the process's (`.shared`) unless their options name another. Connections themselves, and their numbers, are each client's. The process's
  keeps nothing that proves who the client is: no key, and no session of a route with a client certificate or a proxy's credentials (`Route.hasSecrets`), as a session is as good as those. It does make connections to
  one server linkable by it. What's made from files is made once, outside the common lock, for up to 8 sets each (`FileTable`), and again once one of its files is another, by its change time too (`FileIO.Version`), or a pipe is gone or replaced: a `stat` a file (some 26,000
  instructions; twice that for `/etc/ssl/cert.pem`, behind a link), for roots and lists once a second at most, as 140 roots of a `--capath` cost each resumed connection 3.6 M; for the client's own certificates with every connection.
- **A QUIC connection has a UDP socket of its own, hands it on, or shares one** (`ConnectionOptions.datagramSockets`: `.own`, the default, `.handedOn`, `.sharedPerServer`, `.sharedByAll`; `SocketStore` and `SharedSocketStore`, a `ConnectionContext`'s): making, connecting, and closing one takes 8 µs, and took 4 ms in a kernel that was out of sorts (`RESULTS.md`, 2026-12-28). With `.handedOn` one that ended well hands its own
  over in `Connection.deinit`, the last that has it, and `QUICAttempt` asks for it: after a whole handshake, ended by this side (or by the server without an error, or once it was told that the session is over, as quinn's does), with no error of the socket's and the goodbye sent (`QUICSession.leavesSocket`). Whoever gives a connection up for another
  reason (no answer in time, cancelled, a failed exchange) clears `Connection.socketKeeper`, and it's closed. At most 4, for the same route, address, and traffic class, for 5 s by the context's clock: nothing runs by itself, so an old one is closed when
  the context next makes a secure connection. A port links connections as sessions do, for those on the way too, so it's for whoever asks for it, and never where the client proves who it is, has a chosen end, or goes through a proxy (`Route.mayShareSockets`). What a connection got is in `socketUse` of the WebTransport clients.
  - Our connection ID is empty, so the port pair is all that says whose a datagram is. What the old server still says doesn't open with the new keys. A socket with anything in it, or an error, isn't used: the server may not know that the old connection is over.
  - Somebody on the way, or a server that goes by addresses, may take the new connection for the old one: without an answer for 150 ms (`ProtocolRace.keptSocketPatience`; twice the earlier connection's round trip, if that's longer), or on an error before one, the address is tried on a new socket beside the
    kept one, with the next session or none, since each is used once. TCP's wait begins only then, or it would win against a server that's there. Early data always goes from a new socket: whether it got there couldn't be told. Its handshake has to end a second, or eight round trips, after the server's first word, or the request is made again without: nginx may never end it (`RESULTS.md`, 2026-12-29).
  - **A socket that an `EventQueue` has watched is taken from it first** (`-Z`, `AsyncClient`; `EventQueue.release`): `forget` leaves the kernel's registration to the close, and would wake the loop for the socket's next owner. `SocketReadiness.end()` takes its own back.
  - **Sharing one at the same time** (`SharedSocket.swift`): one for each server, connected, or one for all, which isn't. Each connection has an ID of 8 random bytes (`QUICConfiguration.connectionID`) and a `SocketLine`: an inbox of 2 MB at most, and a way to be told. While there's one connection and a thread waits for it, that thread
    reads; else `SocketReadiness`'s one thread reads for all and sorts by ID (and by the source, where the socket isn't connected), and a stateless reset by the tokens that the connections have published. Packets are opened by each connection's own thread or task.
    - **Sends take turns** (`sendingLock`): macOS 27.3 drops datagrams of several threads that are in `sendmsg_x` with one socket at a time, and says that it sent them (`LESSONS.md`, 2026-12-28).
    - An error of the socket's is everybody's, and is given out after what came before it. A line that leaves datagrams with an error behind them tells its owner again. An error for lack of memory ends nobody.
    - The socket stays for five seconds after its last connection, by the time that one left, four without a connection at most. One on which a server never answered, or not any more, while nobody else heard anything either, takes no new connection: a new one gets another port.
    - A thread that waits for a line that others are read for has a pipe meanwhile, so threads need more descriptors than tasks and loops do. WebSockets over HTTP/3 have sockets of their own.
- **TLS sessions are resumed by `Route`** (`SessionStore`): all that makes a connection usable for another request makes a ticket usable for another connection, so one from a
  connection made with `-k` is no use to one without. A ticket is offered once. The store is in memory, and shared by `-Z`'s threads; QUIC's address tokens are kept beside.
  Nobody asks about a certificate again on a resumed connection, so the chain a ticket was given with is judged before it's offered, or early data goes with it, by the roots, lists, and pinned key of now (`ConnectionContext.isTrusted`; a pin may be a file, and counts with `-k` too):
  if it fails, or can't be judged, there's a whole handshake, which says why. With a client certificate the ticket goes only with the very one it was got with, not another in the same file.
  A chain that's refused takes the route's other tickets with it that have the same one, and a connection judges no second one: neither that nor macOS's answer can be interrupted, so the caller's deadline is
  looked at after it, in the handshake. Tickets with more than 64 KB of certificates aren't kept. An address token goes by the same rules as tickets do (once, seven days, the same client certificate).
- **Early data waits for its request** (`EarlyData`, `Connection.isDeferred`): a handshake that may take some isn't begun until there's a head to send with it. The server refusing it means the
  same bytes again on the same connection; a 425, again on this or another. It's sent on another connection only when the server shows it couldn't read it (an older
  version, an alert): one that only hangs up may have acted on it.
  A session remembers the address, HTTP/3 settings, and round trip it came from (`SessionOrigin`): the early request goes only to that address, and a failure falls back once to the usual way.
  With `-Z` a connection belongs to its helper until `didSecure`: the loop writes the request, the helper finishes the handshake with it (`isSecuring`). QUIC's handshake is confirmed only by an
  ACK of a 1-RTT packet, never of a 0-RTT one.
- **A refusal counts against a request only if it says something of it** (`ParallelClient.settle`): behind a farewell (GOAWAY) only the connection's first stream's does, so a server that takes one
  request a connection is asked until all are done, and one that takes none only so often.
- **`--alt-svc` is one hop's `--connect-to`** (`AlternativeServices`, `Hop.target`): the name that's checked, `Host`, and what credentials are compared with stay
  the URL's. Only what a server says over TLS is believed.
- **`--doh-url` is one `ParallelClient` for all threads that make connections** (`SecureNameService`, the `ConnectionMaker`'s, or a blocking `Client`'s own), on a thread of its own that the first question starts and that goes after 15 s without any: ten names at once are two
  questions each on one connection, and who asks for a name that somebody waits for waits along. Each waits by their own deadline on a queue of their own, which the service and an abort both wake, so neither needs the other's lock. What nobody waits for any more is given up, a
  question that a dying connection took along is asked once more. Its options come from the transfer's one by one: not its credentials, headers, proxy, times, `-4`, `-6`, or `-k`; those that there are tell one service's answers from another's. Once there are addresses of one kind, the other has 50 ms more (RFC 8305). The server's
  own name is the system's to find. Both kinds of address are asked for at once: two streams of one connection, or two connections over HTTP/1.1. Good answers are kept for a minute, as curl keeps
  them, that there's no such name too; anything else is this request's failure, and only if the other kind has no address either.
- **A name in another script is made DNS' own where a URL is read** (`InternationalName`, `HTTPURL(inAnyScript:)`), and the URL has that form from then on: for `Host`, SNI, certificates, cookies,
  and what's shown. macOS's ICU does it, as curl has it do, loaded for the first such name (`dlopen`): nobody else pays for it. HTTPBytes asks by a closure, and reads the answer as any host.
- **Nothing more is asked on a connection whose chunk sizes are written loosely** (`5 \r\n`, `HTTP1ChunkedDecoder.allowsLooseSizeLines`): the body is taken, but whoever writes them so may mean another end.
- **`--haproxy-protocol`'s line goes before the server's TLS**, after a proxy's tunnel (`ClientAnnouncement`), and is part of the route: a connection announced as one client isn't
  another's.
- **QUIC moves datagrams in batches** (`DatagramBatch`): `recvmsg_x` and `sendmsg_x`, macOS's own, with one call for each where they aren't there. Batches grow with what comes, and the
  client acknowledges a share of the window rather than every second packet. The send buffer grows from 1 to 16 MiB with the path. CUBIC with HyStart++ (RFC 9438, 9406);
  packets are paced unless the round trip is under 2 ms, where timers are coarser than the gaps.
- **A TLS download waits for a batch** (`ReceiveBatching`): for what comes in a millisecond at the rate things come at, 8 to 192 KB, before the next `recv`. No wait is longer than 2 ms, so a wrong guess about what's still to come hangs nothing. Only for bytes that are sure to
  come, on a connection's own TLS (no tunnel), with no body going out and no `--limit-rate`; without TLS it costs more than it saves. The limit begins at 64 KB, halves after a wait that expired, and doubles after eight that didn't: `SO_RCVBUF` doesn't say what a socket holds. The blocking
  client waits on a kqueue of the connection's (`SocketGathering`, QUIC's too), `-Z` by its loop's own mark (`ParallelClient.gather`). A download over 1 MB gets buffers of 256 KB, until the connection is idle.
- **`-Z` waits for several small responses at once too** (`ParallelClient.gatherResponses`): with eight or more streams on an HTTP/2 connection over TLS, each response would wake the loop, which sends one request in its place. It waits for what half
  of the open streams would bring, by the mean of those that are over, for 0.2 ms at most, and decides that once a turn, after the next requests are out. A known large body is waited for as above instead; an upload, `--rate`, or an expected 100 Continue turns it off. After a wait that
  expired some receives have none, twice as many each time (`ParallelConnection.didWait`): a server a millisecond away sends its responses in clumps, whose rate promises more than comes.
- **Files kept for the user are written when they'd change** (`KeptFile`; `-c`, `--hsts`, `--alt-svc`): after each transfer, as curl does, so that a command cut short has kept what it learned, but only if the store changed, a cookie in the file expired, or someone else touched the
  file. What isn't a regular file is written each time.
- **A head over HTTP/2 or HTTP/3 is written out as text only for who shows it** (`TransferOptions.wantsHeadText`). Its size is counted without.
- **Certificates are checked side by side** (`SharedTrust`): only those who need the same roots wait while they're read; each check has a copy of the verifier, whose arrays are shared.
- **A chain found good isn't checked again for five minutes** (`AcceptedChains`), for the same host, if each byte of it is the same and the time is still within every certificate's of the path. The verifier and what it accepted are one thing (`TrustedRoots.Judge`), handed out together,
  so other roots never see it. Not remembered: refusals, what macOS vouched for (`SystemTrust`), anything with revocation lists, which have times of their own. Looked at every time: that the server has the key (CertificateVerify), a pinned key, `--cert-status`. It's for connections
  without a ticket: after the first, those are resumed and have no certificates at all.
- **A body in memory is sent from where it is** (`UploadWindow`): HTTP/2 seals it from the caller's array, HTTP/3 copies it once, into the blocks QUIC sends again
  from. The window holds the array by a reference and lets go of it on every way out of a request, or a kept connection would keep the caller's body. Files and streams are read into
  its 256 KB buffer.
- **An upload's batches of records grow** (`Connection.growBatch`): 128 KB at first, up to 512 KB once the socket has taken a full one whole, and back to 64 KB when the request is
  over, since a connection may be kept for long. A server that's slow gets no larger ones: they'd be sealed long before they're sent, and counted as uploaded. What the socket took a part of goes
  out before more is sealed (`SecureState.isPartlySent`), so the rest is never moved to make room.
- **A request goes out again by itself only if the server can't have acted on it** (HTTP/2's REFUSED_STREAM, HTTP/3's
  H3_REQUEST_REJECTED, a GOAWAY that leaves it out), or if doing it twice is the same as once.

## WebSockets and WebTransport (`SwurlCore/WebSockets`, `SwurlCore/WebTransport`)

The protocols are HTTPBytes' `WebSocket`, `WebSocketDeflate`, and `WebTransport`, without I/O; here are the connections. Of these the command uses `WebSocketExchange` alone, and carries 174 KB of the others' code nonetheless (Swift's records of types keep it from the linker): 0.7 M of the 45 M instructions `--version` takes,
and no time that shows, so there's no module of their own.

- **`ws:` as a transfer** (`TransferOptions.isWebSocket`, the command's): not `WebSocketClient`, which gives a message when it's whole, but the engine's own request and response, so that `-v`, `-w`, `-u`, cookies, proxies, retries, and `-Z`
  hold for it. `TransferCourse` makes the request one over HTTP/1.1 on a connection of its own; `RequestHeadWriter` adds the handshake's fields. `WebSocketExchange` has the reader stop after the 101 (`HandshakeHead`, around the transfer's handler), checks the
  answer to the key, and gives the handler each message's bytes as they come, from where they were received. `-T`'s body goes out by `Upload`, a message for each read, with the answers to pings and the Close between them. The URL is an `http:` one in the engine.
- **Four ways to wait, one protocol**: `WebSocketClient` waits on the calling thread; `AsyncWebSocket` is for tasks; `WebSocketLoop` has any number of connections on one thread, clients and servers. `WebTransportClient` and `AsyncWebTransport` are the first two for WebTransport.
- **A WebSocket's bytes come out of what looks like a socket** (`Connection`): TCP; TLS; a stream of HTTP/2 (RFC 8441, `ProxyTunnel`, which began as a proxy's tunnel); a stream of HTTP/3 (RFC 9220, `HTTP3Tunnel`). The last two aren't offered unless asked for: with one
  WebSocket to a connection they gain nothing on a clean network, and a server that doesn't take them costs a second connection. A stream has room only once something is received (`isWaitingForWindow`), and QUIC has things to do when nothing comes (`wakeTime`), so all waiting goes
  through `waitForEvents`, and `AsyncWebSocket` asks the shared thread for a turn (`tick`). The loop takes none over HTTP/3.
- **Sending and receiving end apart from each other**: a send that fails is the end of sending (`giveUpSending`), and receiving goes on to what has come, the Close and its reason among it, until nothing is left. Over HTTP/3 the connection's end waits in the same way for what's unread (`ending`).
- **Over HTTP/3 a server is answered whether or not anybody receives** (`lookLater`): 10 ms after a message was taken, or something came that nobody waits for, the shared thread looks, a hundred times a second at most and never while nothing comes. The blocking client answers only
  while it's called.
- **Tasks do the work themselves** (`AsyncWebSocket`): whoever sends frames and sends under a lock, and returns; whoever receives reads and parses. One thread for the process (`SocketReadiness`, BytesSocketsAsync) waits for all sockets.
  **It waits for no WebSocket's lock**, since all others would wait with it: a closure may take its time with a message, and a large one its time to be encrypted. What it came for (`dueCalls`) is done by whoever has the lock, on letting go of it.
- **A body that's made on the way** (`BodySource`; `AsyncBody` for tasks) is one transfer's, over all its requests: its `SuppliedBody` attaches the source before the first request, checks what it
  promises, starts it over (`rewind`) only if something was read, and says `didEnd` once, whatever became of the transfer, one that was never made of an `AsyncClient`'s request included (`AsyncRequest.refuse`): as soon as an answer comes that asks for nothing again, so that whoever
  writes doesn't wait for one that nobody has read. The last bytes of a known size are held back until the source has said that they are: with them the server has a whole request. Too few, too many,
  or a failure end the connection (HTTP/1.1) or the stream, never a body that looks whole; the source's own error is `TransferError.underlying`. A source with nothing for now wakes the thread
  that sends (`BodyWaker`): `ParallelClient`'s through its queue (`BodyWakes`, closed before that goes), `Client`'s through a queue of the body's own, which it can wait for along with the socket.
  Without a size it's sent without `Expect`: small ones would wait a second for nothing.
- **Siblings say things alike**, blocking and for tasks, WebSockets and WebTransport: time that's over is thrown (`.timedOut`), and leaves a connection usable; `close(until:)` gives the peer five seconds unless told otherwise
  (`Deadline.closing`); a ping's time is `roundTrip`, in the loop `roundTrip(for:)`; calls take a `Deadline`, their options a `Duration`, where `nil` is never.
- **WebTransport has no way through a proxy**, so there's no session with a URL that `TransferOptions.proxies` leads through one: it isn't passed by unasked.
- **In `AsyncWebTransport` a turn belongs to who's there**: the shared thread takes it if the lock is free, or else leaves word (`isTurnDue`) for who has the lock, who takes it on letting go; when much comes the session's own task goes on (`isDriving`). That saves the hop to a
  task for each arrival: 22 → 17 µs of CPU for a trip.
- **Tasks may run on the shared thread** (`AsyncWebTransport.executor`, `SocketReadiness.executor`): with a hundred streams nearly all of the CPU time was threads that waited for the session's lock and woke each other. The session's own task runs there too if the one that connected it does, and gives the readers it has
  woken their turn (`Task.yield`) before it goes on.
- **Waits are for "something has happened since"** (`turnCount`), not for a condition: events come once, and another task may use up what one was told of. Whoever finds nothing notes the count, with the lock, and only sleeps if it's still that.
- **What a call causes itself is told by letting go of the lock** (`unlock`): a stream that one task stops, resets, or ends while another waits on it, room that a reset gives back, a rule the server broke in what somebody read. No socket will say so.
- **The server's streams that nobody takes count as open** (`holdPlace(of:)`, BytesQUIC): one that brought all it has is over for QUIC, which would let the server open another, without end.
- **What came before the end is still read after it**: datagrams, streams, and what a server said right before it left, which refuses what's sent to it then (`sendReady`: the refusal is told once everything was received). A session this end closes is over for this end's reason,
  whatever the server answers.
- **Sends made within 25 µs of each other go together** (`flushSoon`): the first leaves at once, the next with the shared thread's turn.
- **Memory is there while bytes are**: a connection's buffers (TLS' two, the message's, the datagrams') may have none at any time they're empty, and whatever fills one makes room first (`ConnectionMemory.swift`), since receiving into no room reads as the end.
  A loop lends one set to whoever's turn it is (`SpareBuffers`, Bytes), and so does `Client` between connections it keeps; a connection alone gives a handshake's buffers up at once, so that the next handshake has them, and the rest after five seconds (`rest(at:)`,
  `QUICSession.restingTime`). Looking whether there's something to send must not take memory again: a connection at rest would never be at rest (it was woken without a pause, a whole core for each). `./footprint` measures each kind against `footprint.tsv`, and with `--work` what a
  message costs in instructions against `work.tsv`, which holds for the machine and macOS it names.
- **A loop lends DEFLATE's coders too** (`WebSocketDeflateCoders`), to peers that agreed to begin each message anew: an encoder for one call, a decoder from a message's first frame to its last, given back before the handler has the message. With history a peer keeps
  its own two, 66 KB: a server for many should offer `.withoutHistory`. A broadcast (`sendToAll`) is compressed once for all that agreed on the same without history (`WebSocketDeflate.Sending` is the key), and kept apart from where each message is made: any
  peer with history writes there in the middle of it. That it didn't get smaller is remembered too.
- **A loop's peers have a budget together** (`WebSocketBudget`, a sixteenth of the machine's memory for all loops of a process): over it, those that hold the most go, and of several loops only one that holds more than its share of the budget looks for them, among
  its own. Only peers with more than 64 KB are counted, by the memory they really take (`ByteBuffer.heldByteCount`): a frame that's only announced has room, whose pages come with its bytes. A message that isn't whole has ten minutes (`messageTimeout`), and the connection says
  whether there's one, as its first frame may leave nothing in any buffer; one that has been given owes nothing, whatever memory it leaves. Peers are in chunks that never move (`WebSocketPeers`).
- **A handshake runs on a thread of its own for tasks** (`connectOnThread`), since it's the blocking client's; cancelling shuts its socket down (`HandshakeAbort`), and wakes a connect that polls, TCP's or QUIC's, through the pipe it makes when first polled. Only looking up a name can't be cut short: `getaddrinfo` can't be.

## Left out on purpose

- **TLS**: the CBC suites (MAC-then-encrypt; they'd have forward secrecy with ECDHE), RSA key exchange and finite-field Diffie-Hellman, CCM, X448, ECH, compressed certificates, ML-DSA.
- **Authentication**: NTLM, SRP, GSSAPI with SOCKS5; of Negotiate, binding a token to TLS' channel (which a server that insists on "extended protection" wants).
- **curl's options**: `--crlf`, `--tcp-fastopen`, `--mptcp`, `--vlan-priority`, `--ech`, `--ssl-sessions`, `--dns-*` (curl has them with c-ares only), `--proxy-http3`, and the protocols that aren't HTTP. `~/.curlrc` isn't read unless it's named (`-K`).
- **Trust**: macOS is asked when no roots are named (the user's decision, 2026-12-24): `/etc/ssl/cert.pem` lacks some newer ones (Sectigo E46, GlobalSign R46), and of 60 well-known sites three were refused.
- **All waiting requests as early data** (`AsyncClient`): it would save 20 responses one round trip of four, and each of the many would need a result, a deadline, a cancellation, and a 425 of its own on a connection that another thread works on. As it is, early data takes the one request the connection was made for: 20 at once take 84.4 ms with it and 84.6 without.
- **Noticing a change of networks at once** (the system's path updates): a connection in doubt is noticed soon enough to begin with.

Not built: a public suffix list for cookies, several WebTransport sessions on one connection, a `shutdown()` for `AsyncClient` (its `deinit` ends it; tests have a hook).

## The command (`SwurlCommand`)

- **`Arguments` spells curl's command line for the parser**: joined letters taken apart (`-sSXPUT`), `-X=PUT` kept as curl means
  it, URLs and `-O` written as options so that their order among the others survives. Its two tables of options that take a
  value are checked against the parser's own by a test.
- **URLs, `-o`, and `-T` never reach the parser** (`Arguments.lists(_:)`), which takes time in the square of how often an option repeats: `-K` files have thousands of them.
- argument-parser is the fork's `combined` branch, through a mirror (`../NativeArchives/ARCHITECTURE.md`, "The argument-parser
  branch"), with its `@DirectParsing`. On a new clone, here and in `Benchmarks`: `swift package config set-mirror --original URL
  --mirror ~/Code/swift-argument-parser` for `https://github.com/apple/swift-argument-parser` with and without `.git`.
- **Options are read in one pass, in order** (`ArgumentReader`), from the command line and from `-K`'s files alike, since a variable or a
  file may change what comes after it. `--next` starts another list; curl's global options go into all of them. Each list becomes a
  `Session` with its own options, over the `Client` of the one before.
- **Arguments are bytes** (`CommandLineText`): the parser has them as `String`s in which a byte that isn't UTF-8 is a private character, and whoever uses a value takes `commandLineBytes`, never `utf8`. So do messages, `-K` files, and variables. `ParityRawCases` has each kind of option.
- **What no command line can hold marks what the reader found out**: `-O` is an `-o` whose value begins with a zero, and so does a URL from a file of them (`--url @FILE`), which is taken without globs and
  saved as by `-O` unless an `-o` is left for it.
- **Help is the parser's text, chosen** (`Help`): a category's page is those blocks of the parser's page whose options the table names, and a test wants every option in it. `--help` is settled by the
  arguments' reader, as in curl at the place where it stands; the parser never sees it.
- **Options that do nothing for HTTP in curl either** (`Arguments.idleNames`, `idleValueNames`) are taken silently: a file of options is often shared. Those that would matter (`--tlsuser`, SOCKS5's GSSAPI) are refused.
- **`--fail-with-body` is a failure from the moment the response has come** (`Session.refusal(_:)`), so everything that follows from one (`--retry`, `--remove-on-error`, no `--xattr`, no `-R`) needs no case of its own.
- **A try that goes on** (`--retry` with `-C -` and a file that had something in it): `Output.startOver()` moves the offset instead of cutting the file, and the next request asks from there. Only what a 206
  from the right place brought was ever added to the file. Each try has a number of its own (`%{xfer_id}`, `--trace-ids`), as in curl.
- **`WriteOutContext` has no defaults**: two values nobody had set were shown as if they were so.
- **Descriptors 0 to 2 are open before anything else happens** (`FileIO.openStandardDescriptors()`): started without them, the first socket would be standard error.
- **Files that options name are read up to 64 MB** (variables 1 GB): `-K /dev/zero` has no end.
- Secrets are written over in the process's arguments before a file of options is read, which can take any time, and else after parsing.
  Which those are is one list, `Arguments.secretNames`, and it's curl's: a password in a URL, `--key`, and `-H` lines stay in sight in both.
- **What a client keeps for a long time has no credentials in it** (`SwurlCore`): passwords and tokens are `SecretBytes`, an `Authentication` clears the fields it made, a request's head and
  the buffers it was sent from are cleared after the request (also when the credentials are in an `Authorization` or `Proxy-Authorization` line of the caller's: `RequestHeadWriter.hasCredentials`),
  a proxy's URL loses its name and password, and HTTP/2 and HTTP/3 never index `Authorization`. `mise run scan` looks through the process's memory for what's left, in sixteen ways of sending some.
  Cookies aren't cleared: they stay in the jar, and in the tables of HTTP/2 and HTTP/3. The command's own
  option strings aren't cleared: it ends with `_exit`.
- **`--trace` is an observer of the same calls as `-v`** (`Trace`): it's given the bytes, and asks for nothing that a transfer without it would do. A chunked upload's frames are shown
  apart from their data; curl shows a chunk whole.
- Launch is most of a small request, so nothing runs that wasn't asked for, there is no Foundation (the parser is built without it), and the program ends
  with `_exit`.
- Two types are classes for the compiler's sake (`Session`, `Client`): as `~Copyable` structures around large ones they kept
  Swift 6.4.4's move checker busy for minutes.

## Tests

- `ParityTests`: about 1,800 command lines through swurl and brew's curl against `ScriptedServer`, comparing requests, output,
  messages, files with their extended attributes, connections, and exit codes, in about ten seconds. `SWURL_PARITY_PROGRAM` names another swurl: an older one, to see a fix's cases fail. Where swurl differs on purpose is in `ParityExceptions`,
  with the reason; an exception that no longer differs fails. Timed cases need `BULK_TESTS=1`.
- `Parity.negotiated`: against a Kerberos realm of its own (`Tests/Servers/kerberos`: macOS's KDC on loopback, without root), by the ticket in a token. `Parity.webSockets`, `WebSocketTransferTests`: `ws:`.
- `HTTP2ScriptTests`, `HTTP3ScriptTests`: servers that misbehave, frame by frame (HTTP/3's on `ScriptedQUICServer`, from Bytes).
- `SecureParityTests` also runs its lines through an `https://` proxy, and asks for names over HTTPS (`Tests/Servers/secure-proxy`, brew's nginx).
- `SecureParityTests`, `HTTP3FallbackTests`, `LiveTests`, `UploadTests`: against a running Firewalk, and over HTTP/3 a Caddy in front of it (`mise run test` starts both).
- `RevocationParityTests`, `CertificateParityTests`: revocation lists, and what's said of certificates, key usages, and the key log, beside curl, on servers with such certificates (`Tests/Servers/revocation`, brew's nginx).
- `ProtocolRaceTests`: who wins between QUIC and TCP, and when, by an invented clock.
- `SilenceWatchTests`: when a connection is doubted, by an invented clock. `SilentConnectionTests`: what becomes of its requests; the network goes away under a scripted server (`.goSilent`: its socket is bound to an interface that's down).
- `SlowQUICTests`: what's remembered of UDP (two of them need node and openssl). `ArrivalTests`: an upload's speed; `UploadSpeedBulkTests` the same in real time (`BULK_TESTS=1`). `PreparedConnectionTests`: connections made ahead, and how many there are in the end.
- `KeptSocketTests`: which sockets are kept and which aren't. Connections from one port go through `QUICFront`, which tells them apart by their IDs, as servers do: `ScriptedQUICServer` goes by the port. So do other tests that make connections one after
  another in one context.
- WebSockets: `WebSocketPeersTests` (scripted peers), `AsyncWebSocketTests` (Firewalk's; over HTTP/2 through the Caddy, with `GODEBUG=http2xconnect=1`), `HTTP3WebSocketTests` (scripted, and hyperium's `h3`: `../WebSocketComparison/HTTP3`, its port in
  `SWURL_HTTP3_WEBSOCKET_PORT`; `mise run test` doesn't start that one). Autobahn's suite is `../WebSocketComparison/conformance`.
- WebTransport: `WebTransportTests` and `AsyncWebTransportTests`, on `ScriptedQUICServer`; real servers are in `../WebTransportComparison`.
- `ResponseReaderTests`: the engine, every response in pieces of several sizes.
- **Hostile text** (cookies, HSTS, `Alt-Svc`, a name server's answers, `.netrc`, `-K`) is `Tools/fuzz`'s too: `SwurlFuzzing`, a target that only Fuzzing uses, writes what was read and reads it again.
- `Tools/check --only tsan swurl` runs `SwurlCoreTests` with ThreadSanitizer: after a change to a lock, a thread, or who has a socket.
- **Loopback only**, so that a test never waits for a firewall's prompt.
- `./internet` (`mise run internet`) isn't a test: it asks real servers by every protocol, as curl does, and says what differs.
