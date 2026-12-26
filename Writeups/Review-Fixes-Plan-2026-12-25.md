# Plan: the fixes from the review of swerf, swing, and the work around them (2026-12-25)

All findings of the review but 10 (Foundation in the argument-parser fork, which is on another machine). Base: `786f71f`.

Three lanes, each with its own packages and its own clone of the repository (`~/Scratch/fixes-1225.noindex/{shared,values,swerf}`, a branch of the same name). A lane edits only what it owns.
Lane *shared* commits the API below first, and the others take it with `git pull`.

| Lane | Owns | Items |
|---|---|---|
| shared | `BytesSockets`, `BytesCommandLine`, `BytesTerminal` (new), `BytesTestSupport`, `Bytes/Package.swift`, `swurl`, `swing` | 7, 14, 16 (the prompt), 17, 18, 15 (swurl's escaper) |
| values | the other modules of `Bytes`, the archive packages, `Disk`, `NativeArchives` | 6, 8, 9, 11, 12, 15 (NativeAEA, `unwrap`), 16 (`unwrap`'s prompt on the shared one) |
| swerf | `swerf` | 1–5, 13, `ARCHITECTURE.md`'s two errors, then 14, 16, 18 on the shared API |

## The shared API

**`BytesSockets/SocketOptions.swift`.** `enum SocketOptions`, all static, no errors thrown: `errno` says why.

- `set<Value: BitwiseCopyable>(_ descriptor: Int32, _ level: Int32, _ name: Int32, _ value: Value) -> Bool` (discardable), of the value's own size.
- `value(_ descriptor: Int32, _ level: Int32, _ name: Int32) -> Int32?`
- `takeError(_ descriptor: Int32) -> Int32`: `SO_ERROR`, or `errno` when it can't be read.
- `setTrafficClass(_ descriptor: Int32, _ family: Int32, _ value: Int32) -> Bool`: `IPV6_TCLASS` or `IP_TOS`.
- `bind(_ descriptor: Int32, _ family: Int32, toInterface index: UInt32) -> Bool`: `IPV6_BOUND_IF` or `IP_BOUND_IF`.
- `setNonblocking(_ descriptor: Int32, _ isNonblocking: Bool)`, `setCloseOnExec(_ descriptor: Int32)`.

**`SocketAddress`:** `bind(_ descriptor: Int32) -> Bool` and `connect(_ descriptor: Int32) -> Bool`, for the ten `withAddress({ Darwin.bind(…) })`.

**`BytesSockets/DifferentiatedServices.swift`.** `enum DifferentiatedServices { static func trafficClass(named: some StringProtocol) -> UInt8? }`: AF11–AF43, CS0–CS7, EF as the byte (DSCP << 2), whatever the case. Each tool keeps
the names only it has, and its own rule about case.

**`BytesSockets/NetworkInterfaces.swift`.** `getifaddrs` walked once: `NetworkInterfaces.first(where:)`, given for each address its interface's name, flags, address, and broadcast address, all copied (`SocketAddress`).

**`BytesCommandLine/CNumber.swift`.** `enum CNumber`: `unsigned(_:base:)`, `signed(_:base:)`, `double(_:)`, each `-> (value, rest: Substring)?`: `strtoul`, `strtol`, `strtod`, `nil` for no number at all.

**`BytesCommandLine/CTime.swift`.** `CTime.text(_ seconds: Int, _ format: [UInt8], isUTC: Bool) -> [UInt8]`: `strftime`, for formats that users write.

**`BytesTerminal`**, a new module (on Bytes and BytesCrypto, so that `BytesCommandLine` stays without crypto): `PasswordPrompt.read(_ prompt: String, isInterrupted: () -> Bool) -> Answer`, where `Answer` is `.text(SecretBytes)`,
`.none` (no terminal, or Ctrl-D), `.interruptedByKey`, or `.interrupted` (`isInterrupted` said so; asked every 0.2 s). It's `NativeArchives`' `readTerminalPassword`, moved: `/dev/tty`, echo off, a byte at a time; the terminal is always
restored before it returns, and it never raises a signal itself.

**`BytesTestSupport.Program`:** `input: [UInt8]?`, `directory: String?`, `timeout`, an environment taken as it is, and output as bytes beside the text.

## swerf

1. **Packet numbers past 2^54** are refused where they're parsed (`DatagramHeader.read`: `nil`, as for a datagram too short), as results are. Test: two streams, both roles.
2. **`ECONNREFUSED`** ends a UDP sender's stream as any other error. Checked against a client that begins listening late: the greeting comes first, so nothing is refused before the peer has a socket.
   Test: a client that vanishes; the server is free for the next test.
3. **Starving streams:** with something still to send and a stream blocked, the queue is asked without waiting (`kevent`, timeout 0) before the next turn. A system call a turn: measured against asking every fourth turn. TCP and UDP alike.
   Test: 8 streams, none below half the mean.
4. **`-n`/`-k` at a server that sends:** over TCP its senders get the budget, so an end sends exactly what iperf3's does. Not with `-O` (the two ends leave the omitted part at different moments: the client would wait for bytes that
   were counted as omitted), and not over UDP (a lost datagram): both go on until told, as now. A server that's done doesn't `shutdown`: iperf3's client takes the end of a stream for the end of the test. It keeps the connection and waits for the
   client's word. The budget is the peer's number: bounded as parameters are. Test: exact counts with each program at the other end, `-R` and `--bidir`, `-n` and `-k`, `-P 1` and `4`.
5. a. `setGoal` runs once, before any worker starts. b. After a stall the next interval's end is the next one of the grid that's still to come. c. The prompt is `PasswordPrompt`, only when standard input is a terminal (as now); an
   interruption ends the program as the signal would. d. Signals interrupt blocked writes (`watchSignal(_:interruptsCalls: true)`), and `Output.flush` gives up once one has come.
13. Unpaced UDP: 64 KB, 256 KB, and 1 MB a call, on a quiet machine. Changed only if cycles or throughput gain, not instructions alone.

## Values

- **6, 12. JSON numbers:** more than 19 significant digits are cut to 770 and a sticky one before `Double(_:)`, leading zeros of digits and exponent dropped: no text is too long, and the result stays correctly rounded.
  Significant digits are counted from the first that isn't zero, so `0.00123…` takes the fast path (the power's index is checked). `.0` is dropped from bytes, not from a `Substring`. Names are compared by their `utf8`.
  Tests against `strtod`: both sides of every limit, halves, and long zeros.
- **`append(asciiDecimal:fractionDigits:)`:** the documentation says where it stops rounding as C does (2^53 / 10^digits).
- **8.** The link's path in the error; the same condition for the bytes expected as for those reported.
- **9.** The padding is decoded within `withDataIndependentTiming` too.
- **11.** `eraseDeadStack` writes its room once (a fill the optimizer must keep: an empty `asm` that reads it). 7z's `read` and `reset` clear the state they own, and the stack only at the stream's end. `SecretScan --strict` finds no more
  than before, in 7z's rows too.
- **15.** NativeAEA reads its response with BytesJSON (repeated names refused, as now; size limits first), `unwrap` writes `-j` with it.

## Order, and what ends it

1. This plan is reviewed. 2. The lanes run. 3. Their branches are merged in the *shared* clone, and one reviewer reads what's new in API, concurrency, and secrets. 4. Tests, thresholds, and codegen gates of every package that changed or uses
what changed; timings of swerf on a quiet machine. 5. The result goes into the live tree as uncommitted changes, without the pins of the parser's stand-in; outcomes are added here, `LESSONS.md`, `PACKAGES.md`, and the `RESULTS.md` of each package.

## The plan's review

All of it accepted; where it differs from the text above, this counts.

- **JSON:** Xcode's `Double(String)` misrounds an exact tie followed by zeros past about 768 digits. Where nothing but zeros was cut, the kept digits lose their trailing zeros too. The exponent is combined first and clamped last.
- **`SocketOptions.set` takes an `Int32`:** a generic one would pass an `Int`'s 8 bytes, which `IPV6_V6ONLY`, `IPV6_TCLASS`, and `TCP_MAXSEG` refuse. Other types go through `setValue(_:_:_:bytesOf:)`.
- **swerf's output** gives up only while a signal is pending and hasn't been taken: `-J`'s report is written after the signal. It needs a write loop of its own, since an interrupted `write` returns a short count.
- **A sending server's budget:** no `shutdown` when it's spent (iperf3's client then never ends); no receive timeout once everything expected has come; a client with a goal ends when a receiving stream has failed or all have ended.
  Counts are `ceil(n / l)` blocks in all.
- **`setGoal`** still waits for the end of an omitted part. The queue is also polled for streams that wait for a file.
- **7z** clears the stack after each synchronous stretch of reading: the next may be on another thread. `eraseDeadStack` does without an `asm`, which a build without C hasn't got.
- **`PasswordPrompt`** can't restore the terminal when a signal's default action ends the process: its callers catch the signals.
- **`NetworkInterfaces`** gives every entry, also those without an address.

## Outcome (2026-12-25)

All of it is done but 10. Two reviewers read the merged code; what they found, and what the checks found after that, is fixed too:

- A 429-byte JSON number stops the process inside the standard library's `Double(_:)` (it did before as well). BytesJSON reads numbers itself now.
- swerf: a server waited for ever for a client that ended its stream and said nothing; output to a named pipe with a little room still hung; a stream that broke under `-n` ended with exit code 0. A UDP receiver's allocations depended on the scheduler.
- swurl launched slower for importing BytesJSON: the escaping is in `Bytes`. 7z made an object for each decoder without need.

| Item | Result |
|---|---|
| 3 | `-P 4`: 19 MB and three times 5,195 → four times 3,865 MB; the same total |
| 11 | `eraseDeadStack` 2,677 → 1,376 instructions; `unwrap test` of 3,000 small encrypted files −4.2% (20% was the estimate) |
| 12 | Decimals written 2.1–2.7 times as fast, by instructions; small ones with many digits read 2.5 times as fast (4 was the estimate) |
| 13 | 256 KB a call: 16,332-byte datagrams 39.5 → 47.9 Gbit/s; 1,400-byte ones unchanged |
| 15 | `unwrap list -j` −27% instructions |

Not checked: Linux, the packages' tests that need data this Mac hasn't got (7z's AES with Zstandard, Brotli, and LZ4 among them), swing as root and beyond loopback.
