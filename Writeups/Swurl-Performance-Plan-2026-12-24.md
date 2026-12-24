# Plan: batches for TLS downloads, less work a request, short records (2026-12-24, M1 Max)

Items 4a, 4c, 4d, 4e, 4f of `New-Code-Survey-2026-12-24.md`. Done by 15:00, so: small steps, each measured alone, and whatever doesn't gain is taken out.

## 4a. TLS downloads over TCP wait for a batch

Now a TLS download wakes for 22 KB at a time. QUIC waits for many bytes with `NOTE_LOWAT`, for a short time at most; TCP does the same.

- **How long, how much.** The connection keeps a smoothed rate (bytes from the end of one receive to the end of the next). It waits for `rate × 0.5 ms`, down to a power of two: at least 16 KB, else it doesn't wait; at most 192 KB.
  A slow link (under 32 MB/s) never waits. **The wait ends after 1 ms whatever comes**, so no mistake about what's still to come can hang a transfer; it costs 1 ms.
- **What's to come.** Never more than the body's announced bytes that aren't here yet (less what's received and not opened or used). A body that doesn't say: as much as any, once 1 MB of it has come.
- **The kernel's buffer.** At most half of `SO_RCVBUF` as it is then (it grows from 128 KB): a mark the buffer can't reach would close the window.
- **Not** through a tunnel or an `https` proxy (the socket's bytes aren't the server's), not while a body goes out (window updates are small), not when held to a speed, not without TLS (measured before: 10% worse).
- **Buffers.** Ciphertext 64 → 256 KB, and `received` too, once 1 MB or more is known to be coming.
- **One at a time:** `kevent` with `NOTE_LOWAT | EV_ONESHOT` before the receive, on a kqueue of the client's. Not `SO_RCVLOWAT`, which stays on the socket and would hold up every later wait on it.
- **`-Z`:** the loop's own knote gets the mark; the connection is in a list of those that wait, whose earliest end bounds the loop's wait; when it's over, the mark goes back to 1, and the next wait tells of what's there. Watching anew
  (`watchReading(_:true)`) puts it back to 1 as well.

Gates: cycles for 1 GB and 100 MB over HTTP/1.1 and HTTP/2, 8 × 100 MB `-Z`; many small ones unchanged; a server that sends, stops, and sends (delay at most 1 ms each); a Content-Length that isn't kept.

## 4c. Small requests

1. HTTP/2 and HTTP/3 heads are written out as text only for whoever wants it: `TransferOptions.wantsHeadText` (`true` unless said), which the command clears without `-i`, `-I`, `-D`, `-v`, `--trace`; `-w` keeps it (`headerLines`).
   `headerByteCount` and the limit count the same bytes without the text.
2. The three paths are read from the parser's options once (with 4d).
3. `OutgoingBody.transfer` is `weak`: an ordinary reference instead, the circle broken where the body is dropped, and in `stop`. (The survey's prototype had `unowned(unsafe)`; that isn't needed.)

## 4d. Kept files are written when they change

After a transfer each of `-c`, `--hsts`, `--alt-svc` is written anew. curl does the same, so a run that's cut short has kept its cookies: that stays. But: the first time always (the file is made, or put in this form); after that only if the
stores say something changed (a count that goes up with every change), or a cookie written has expired since; and then only if the contents differ from the last ones written. `-`, and what isn't a regular file, gets it every time, as now.
A failed write is tried again after the next transfer.

## 4e. Short records

`AESGCM.seal(copying:)` under 256 bytes: copy, then the in-place `seal`, which has the short paths. `open(copying:)` under 128 bytes: the same with `open`, which checks before it decrypts (a forged message leaves ciphertext, as documented:
no plaintext). Benchmark first: a record of 16 to 255 bytes sealed and opened, both key sizes, against the present code. The longer paths don't change.

## 4f. Certificates checked side by side

`SharedTrust`'s lock covers loading only. `TrustedRoots` is split: `verifier(for:)` (mutating, under the lock) and a static check with a copy of it (arrays shared, `Sendable`). macOS's own check runs outside too (Security is thread-safe).

## Checks

Each has a test that fails without it. All swurl suites and the bulk test; Bytes' crypto suites in three builds, `ct-gates` for GCM, codegen gates; thresholds of swurl, HTTPBytes, and Bytes; `./internet`. Results in the `RESULTS.md` files.

## Outcome

All five are built. What changed on the way:

- **4a**: the review showed by probe that half of `SO_RCVBUF` can be more than the socket ever holds, so the limit begins at 64 KB and learns instead. It also found a mark left on a connection used again, and one restored on a closed descriptor. Waits are for what comes in 1 ms
  (not 0.5), from 8 KB (not 16), 2 ms at most (not 1): a third less work at 100 Mbit/s, the same elsewhere.
- **4d**: a file that somebody else changed or removed is written again, as it was before (review).
- **4e**: sealing takes the short path up to 64 bytes only: at 100 and 200 it lost 3 to 5%.
- **A second review, of the code**: no hang, no difference in output; three slips in `-Z` (large buffers never given back; two waits counted wrongly), fixed.
- **4f**: gains on many local handshakes, nothing measurable with 16 hosts on the internet, where the network decides.
