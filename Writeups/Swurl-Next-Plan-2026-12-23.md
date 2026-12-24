# swurl: the internet, uploads, and the QUIC race (plan, 2026-12-23)

What follows `Swurl-Plan-2026-12-23.md`'s "Not done": first a run against real servers and what it turns up, then uploads
over HTTP/2 and HTTP/3, uploads over HTTP/1.1, and QUIC and TCP tried at once. Cookies, launching, and curl's smaller options wait.

Everything here was measured on another Mac than `swurl/RESULTS.md`'s first tables: **Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1
(26C91), Swift 6.4.4**. Times aren't comparable with the M3 Ultra's; allocation, system call, and codegen gates should be the same.
The argument-parser fork's `unwrap` branch isn't on this Mac, so swurl is built here with a stand-in (its `@DirectParsing` does nothing), from a
scratch package whose sources are links to these: launch figures from here count for nothing.

## Investigated first

| Question | Answer |
|---|---|
| Does it work on the internet? | Yes: 45 of 48 requests (HTTP/1.1, 2, 3) had the same status, version, and size as brew's curl. 28 MB from dl.google.com byte for byte the same by all three |
| The other three | example.com, twice: 60. Its chain ends at an SSL.com root that `/etc/ssl/cert.pem` hasn't; curl refuses it too with that file. Which roots are trusted is a documented choice: the user's to change. caddyserver.com, once: 12 bytes' difference in size, probably the page's |
| Bad certificates (badssl.com) | What must be refused is. Not spoken, by design: finite-field DH, RSA key exchange. rsa8192 ends with 35 where curl says 60. incomplete-chain gave both programs different answers from run to run: open |
| `--http3` where UDP is dropped (github.com) | TCP connects after 345 ms; curl's after 145 |
| HTTP/1.1 upload of 100 MB from memory | Already the kernel's time: 18 ms; a bare C loop, 90 combinations of send size, `SO_SNDBUF`, `SO_SNDLOWAT`, and blocking or not, has medians from 17 ms. URLSession 19, NIO 19 |
| HTTP/2 upload of 20 MB from memory | 8.7 ms of CPU time to NIO's 5.9. The body is copied into a 256 KB buffer, though `HTTP2ClientConnection` frames the caller's bytes where they are |
| HTTP/3 upload of 20 MB from memory | 15 ms of CPU time, URLSession 19, libcurl 52. The same copy, then QUIC's own into its ring (which it needs: sent again if lost) |

So HTTP/1.1 uploads get no change here. The M3 Ultra's 16 ms to URLSession's 13 can only be looked into there: the probe is described in `RESULTS.md`.

## 1. The internet, as a check that can be repeated

`swurl/internet` (`mise run internet`): a list of URLs through swurl and brew's curl by each protocol, comparing exit code, status, version, and size; one
large file compared by checksum; certificates that must be refused. Never part of the tests, which stay on the loopback interface. A difference is printed; sizes of
pages that change are not compared. One request at a time to each host.

The reference tools go in the `Brewfile`: curl, nginx, wget, xh, caddy.

## 2. Packet numbers are skipped now and then (RFC 9000 §21.4)

A server that acknowledges what it can't have received makes a sender go faster than the network allows. One 1-RTT number is left out from time to time; an
acknowledgement that covers it ends the connection with PROTOCOL_VIOLATION.

- `PacketSpace` keeps one skipped number at a time (`skipped`) and the number at which the next is due (`nextSkip`). The next isn't skipped until
  something above the last was acknowledged, so one is enough to remember.
- Due after a random 64 to 319 packets at first, twice as many each time, up to 2^17: a small request never skips, a long upload pays nothing.
- Only 1-RTT: the handshake's spaces have a few packets, and their keys are gone soon.
- The number is left out in `finishPacket`, once a packet has really been written: `sendPhaseStart` then never lies before a gap that looks like a packet sent.
- When the skipped number is at or below the frame's largest, all of the frame's ranges are gone through on a copy of the reader first; only then is any settled. (Settling
  as they're read would count a stream as delivered before the lie is noticed.)
- The places come from a small random state kept in the connection, seeded from the generator `init` is given: tests stay repeatable.
- Effects on others: a skipped number counts in loss detection's distance of three, so a packet before one is lost to a reordering of two; as in quic-go, accepted.

## 3. Uploads over HTTP/2 and HTTP/3 without the first copy

- `UploadWindow` (SwurlCore): the body's next bytes, either lent (an array and a range of it: one retain) or in a buffer that files and streams are read into. It
  has `unread`, `consume(_:)`, `unreadByteCount`, `isEmpty`, `release()`. It takes `ByteBuffer`'s place in `HTTP2State` and `HTTP3State`.
- `Upload.take(into:isReady:)` lends what's in memory, whole; files and streams are read as before.
- Framing doesn't change: `sendData(byteCount:…)` takes as much as fits. HTTP/3 then writes one DATA frame for the body rather than one for each 256 KB.
- What's lent is let go when the exchange ends, on every path (one `defer` at the top: HTTP/2 still sends framed bytes after a cancel): a kept connection mustn't hold a caller's 100 MB.
- The 256 KB buffer is made only when a file or a stream is read.
- Then, measured apart: how much is sealed for each `send` (64 KB now).

## 4. QUIC and TCP at once for `--http3`

- QUIC starts on the first address. TCP starts when that has failed, or after a delay: half of `--happy-eyeballs-timeout-ms` (100 ms by default, as curl), at most half the time there is, never 0
  (which `Deadline` takes for none). At the same moment QUIC tries the first address of the other family, too: a dead IPv6 doesn't cost HTTP/3.
- TCP that connects while no server has answered over QUIC wins. **A server's first packet doesn't win yet**: anyone on the path can write one, and what follows may be lost. It stops new TCP attempts; those under way,
  or the one that has connected, are kept, without TLS, until QUIC's handshake is complete. QUIC that fails, or falls silent for a second after it was heard, loses to the one that's kept, or to TCP from the beginning.
- TCP that fails leaves QUIC its own time (refused, deadline, idle timeout): the 300 ms limit goes, since nothing is waiting any more. Then TCP's failure is what's reported.
- A certificate that isn't trusted ends it, as now. `--http3-only` doesn't race.
- Both on one thread. `Connection`'s race between addresses becomes `ConnectionRace`, `~Copyable`: it starts what's due, says what to `poll` for and until when, is told what came, and closes what it
  still has when it goes. When what starts is decided by a value given the time (`RaceClock`), without sockets. `Connection.connect` drives the race alone, one address without a deadline still by a blocking `connect`.
- `QUICSession` says what it waits for (its `poll` events, its next time, whether a refusal is kept). QUIC is looked at before TCP, so a tie is QUIC's. A session that loses after it was heard from says goodbye.
- The winner blocks again when there's no deadline, and says so.

## Tests and gates

- QUIC: a server that acknowledges a skipped number is told PROTOCOL_VIOLATION, also when that's in its second range, whose first would have settled a stream; an honest one over a bad network never is, with the skips counted;
  a skip just before and after a key update; no number is sent twice.
- Uploads: bodies of varied bytes from memory (`--data-binary`, a form of bytes, file, bytes) and from files, compared byte for byte over HTTP/2 and HTTP/3; an early error, STOP_SENDING, a resend after REFUSED_STREAM, a second upload
  on a kept connection; the caller's array uniquely referenced afterwards; no 256 KB buffer for a body in memory (an allocation gate).
- The race's decisions, with an invented clock: due at the delay exactly; at once on refusal; 0 ms and short deadlines; both ready at once; TCP refused, then QUIC late; one packet, then silence. End to end on
  the loopback interface: UDP silent, UDP refused, both refused.
- Every gate and threshold checked on this Mac before and after. Rows before and after in one interleaved run.

## Done, and what changed on the way (2026-12-23)

All of it. Results: `swurl/RESULTS.md`. A second review, of the code, found two defects by probes, both fixed: a second TCP attempt kept waking `poll` while the first was held (a busy loop), and a server's repeated
packets renewed the patience that holds TCP back. So:

- The patience counts from the server's first answer: a second, or half of what's left before a deadline. Not from its last.
- When TCP connects, its other attempts end.
- With TCP refused and QUIC silent it's over 3 s after the last address was started, not at QUIC's idle timeout; and every address gets its turn (six at once).
- The uploads' buffer rule is tested by what's let go of, not by an allocation gate.

Not done: the poll loop beside a held TCP connection has no test of its own (it was checked with the review's proxy); an HTTP/3 upload echoed by a real server; badssl.com's incomplete-chain, which answered both
programs differently from run to run.
