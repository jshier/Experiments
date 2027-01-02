# swurl: results

`mise run compare` makes the first tables, `mise run libraries` the second, and `mise run bench` checks the gates. How it's built: [ARCHITECTURE.md](ARCHITECTURE.md).

## 2027-01-02: the library's own ways (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3 to 9)

Items 42 to 49 and 51 to 53 of `../Writeups/Network-Survey-2027-01-01.md`.

- **A request by tasks that brings no options: 9 → 6 mallocs** (gate lowered). An `AsyncClient` has its defaults made once; options of one's own are still made for each request by whoever makes them.
- **Ten names at once by DNS over HTTPS** (`-Z`, a server that takes 50 ms for an answer): 120 → 80 ms, where brew's curl takes 70 to 80; 10 TLS connections to that server → 1.
- **The roots' files are asked about once a second**, not for each connection: with 140 files of a `--capath` that was 3.6 M instructions of every resumed connection.
- **A launch** (`--version`, `Tools/build-cli`'s program, the least of 41 in turns, twice) takes 27.68 M instructions, 27.42 before all 53 items, and 33.8 M as released (1.0.0). Ten symbols more are looked up (738), and the program is 0.4 MB larger. Five more went with two small changes, which
  the instructions don't show. `swing` takes 20.7 M now (27.9 released), `swerf` 23.9 (33.4), `unwrap` 36.2 (36.7), each with its standard descriptors opened first.

## 2027-01-02: a hop apart from the options (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 8 to 12)

What's decided for one request has a structure of its own (`Hop`), made anew for each, where the transfer's options were changed and put back. Instructions of a whole run, the kernel's among them, the least of 25 in turns (of 4 with 20,000 requests), all on one kept connection:

| | before | after |
|---|---|---|
| 100 requests | 40.51 M | 40.43 M (−0.2%) |
| 20,000 requests | 1,673 M | 1,660 M (−0.8%) |
| the same, `-Z --parallel-max 1` | 2,017 M | 2,001 M (−0.8%) |

`Request_head` (2,609 instructions) and the mallocs (none for `GET_small`, 9 for `GET_small_tasks`) are as they were. As a structure that can be copied it was copied, in the initializers and on the way out of them: 640 instructions more for each request, 0.8%. So it's `~Copyable`, and whoever needs
another says so (`Hop(copying:)`). And `var options = options` in the course's initializer copied all of the options twice: only the transfers that change them do that now.

## 2027-01-02: what 41 repairs cost (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 3)

Items 1 to 41 of `../Writeups/Network-Survey-2027-01-01.md`, together, against the program before them (`cc631305`). A launch (`Tools/build-cli`'s program, `--version`, 41 in turns): 27.55 → 27.57 M instructions at the least, 27.61 → 27.63 M in the median. Stripped it
has 5.58 MB, 5.45 before.

- **A request's head: 2,662 → 2,609 instructions** (gate lowered), with a question more: whether it has credentials, and is to be cleared. Asked of every field and of the proxy for each request it was 2,922. Now the options know it from when their fields are set, and what's asked of
  the proxy is kept beside it: a look into an optional of 333 bytes copies them all.
- **Mallocs of a request by tasks: 11 → 9** (gate lowered).
- **The thread that all WebSockets share waits for none of them any more**: while a closure had a message, or a large one was being encrypted, all others' news waited too, 4.6 s in one test under ThreadSanitizer. For that each call of a WebSocket's looks once more after letting go
  of its lock (a fence and a load; not measured by itself).
- `./footprint` is within every limit (idle tasks' WebSocket at rest 2.9 KB, limit 5), and all thresholds hold.

## 2027-01-02: `ws:` and `--negotiate` in the command (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 13 to 20)

Whoever asks for neither pays nothing for them: the GSS framework is loaded at the first need (`NegotiationTests` looks at what a launch loads), and the program imports as many symbols as before (742). `Tools/build-cli`'s program before and after, in turn, the least of 25 runs each, twice, on loopback, M instructions:

| | before | after |
|---|--:|--:|
| `--version` | 27.8, 27.9 | 27.7, 27.9 |
| A GET of 3 bytes | 29.3, 28.9 | 29.3, 29.2 |
| 100 on one connection | 36.6, 36.2 | 36.4, 36.6 |
| 100 with `-Z` | 47.8, 48.0 | 48.2, 47.7 |

(Not stripped or signed, unlike the launches below.)

## 2027-01-01: tasks on the client's own thread (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 7 to 30)

`AsyncClient` needed 1.5 to 3 times the CPU time of the blocking client and up to 2.5 times that of Rust's on one thread. Nearly all of it was threads that wake each other: a task leaves a request and wakes the client's thread, which has the response and wakes a thread for the task. Rust's clients run their
tasks on the thread that has the sockets (tokio's `current_thread`). Ours can now too, if they ask for it: `withTaskExecutorPreference(client.executor) { … }`.

Three rounds, everybody in turn, `LibraryBenchmarks` itself, load 9 to 16: medians of CPU ms and of millions of instructions, bold what is the least or within 2% of it. "Before" is the program of 2026-12-31. (The others have the main tree's change of the same night to `Response` too, which takes its memory instead of copying it.) The rows are `./turns --rows …`'s, with a client "swurl (tasks, one thread)" more.

| | before | tasks | tasks, one thread | hyper, or h3 | reqwest |
|---|--:|--:|--:|--:|--:|
| HTTP/1.1, 13 B ×1000 | 23.2 · 162 | 23.3 · 150 | **13.9** · 108 | **13.7** · **104** | 18.1 · 154 |
| HTTP/1.1, 2 KB of JSON ×1000 | 23.9 · 168 | 23.1 · 154 | **14.7** · 114 | **14.8** · **108** | 19.1 · 159 |
| HTTP/1.1, 13 B, 16 at a time ×1600 | 34.6 · 193 | 33.9 · 168 | 23.0 · 148 | **15.1** · **107** | 25.1 · 183 |
| HTTP/2, 13 B ×1000 | 25.7 · 185 | 25.3 · 171 | **16.5** · **131** | 17.8 · 138 | 21.6 · 182 |
| HTTP/2, 13 B, 100 at a time ×2000 | 36.3 · 245 | 26.0 · 213 | **16.2** · **173** | 22.6 · 187 | 27.1 · 267 |
| HTTP/2, 2 KB of JSON, 100 at a time ×2000 | 37.7 · 283 | 35.0 · 253 | **20.1** · **214** | 24.8 · 230 | 32.5 · 307 |
| HTTP/2, 10 KB, 16 at a time ×1600 | 32.5 · 272 | 31.7 · 256 | **20.6** · **205** | 25.7 · 226 | 27.1 · 288 |
| HTTP/2, POST 1 KB, 16 at a time ×1600 | 27.9 · 181 | 24.4 · 164 | **13.0** · **133** | 27.3 · 183 | 30.9 · 244 |
| HTTP/3, 13 B ×1000 | 27.1 · 186 | 26.2 · 174 | **17.4** · **132** | 19.1 · 178 | 47.8 · 421 |
| HTTP/3, 13 B, 16 at a time ×1600 | 17.8 · 165 | 16.7 · 146 | **7.90** · **110** | 8.49 · 128 | 14.7 · 219 |
| HTTP/3, 13 B, 100 at a time ×2000 | 22.2 · 239 | 16.7 · 158 | 10.3 · **148** | **8.51** · **149** | 19.1 · 262 |
| HTTP/3, 2 KB of JSON, 100 at a time ×2000 | 37.6 · 328 | 25.7 · 206 | **15.6** · **192** | 18.4 · 280 | 33.0 · 443 |
| HTTP/3, 10 KB, 100 at a time ×2000 | 32.0 · 374 | 30.1 · 284 | 22.5 · **255** | **21.8** · **257** | 81.6 · 661 |
| HTTP/3, POST 1 KB, 16 at a time ×1600 | 31.6 · 214 | 28.2 · 198 | 19.2 · **168** | **16.5** · 173 | 27.5 · 305 |

- **On one thread ours needs the least CPU, or within 2% of it, in 10 of 14 rows**; before it was behind in 13. It still is with 16 connections over HTTP/1.1 (23.0 ms, hyper 15.1; the least of three 19.1 and 14.3, and reqwest, which does as much as ours, 25.2), with 100 small ones and POSTs over HTTP/3 (1.21 and 1.17
  times, with no more instructions), and with 10 KB (1.04).
- **A question asked of every stream for every request** (also without the executor): `isAllHeldBack` made an array of all transfers on a connection and sorted it, for each request that waited for a stream and each that left one. With 100 at a time over HTTP/3 that was 30% of the time: 310 → 194 M instructions.
- **Mallocs**: 11 a request (9 since 2027-01-02: a request's lock is a `Mutex` in it, where it was an object with memory of its own) by tasks with the options of who gives none, four fewer than with the same code before: the four options that are nearly always `nil` have no object of their own now (`SharedOptional`); 8 with options that are made once. A gate has them, and the system calls: six with the server's two (`Allocations:GET_small_tasks`).
- `./footprint` is within every limit, most of them far: an idle `AsyncWebSocket` at rest 2.8 KB (limit 5), a loop's server peer 1.6 (1.8).

What didn't pay:

- **One copy of the default options for the whole process** (`init() { self = Self.usual }`) saves all seven mallocs and no time: 365 ns to make and drop them, 302 with the mallocs. With 8 threads 4,074 ns against 381, since each counts the same seven objects. (Measured by the review.)
- **No object for usual values at all** (`Shared` with an optional storage and the usual value's address): a `_read` with two `yield`s isn't inlined: 13 mallocs for 8 and 12% more instructions.
- **A timer in `EventQueue` in place of a time with each wait**: 400 to 1,000 instructions of 49,000 less in C, 250 of 50,900 in our echo server. Taken back.
- **The system call that looks whether a kept connection is still good** (3% of a small request over HTTP/1.1) could go where the loop has just heard from the server. Left: it's what saves a request that the server has hung up on from being sent twice.

## 2027-01-01: launching (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5)

A launch is mostly dyld looking up the symbols a program imports (`../LESSONS.md`, "What a launch costs, symbol by symbol"). `mise run build` is `Tools/build-cli` now, which links with optimization across the whole program, and the argument parser neither reflects nor decodes unless a package asks for it (`DynamicParsing` and `Codable`, `../NativeArchives/ARCHITECTURE.md`). 61 starts in turns by `posix_spawn`, without a shell; the least, and in brackets the median. Both programs stripped and signed with the hardened runtime.

| `--version` | 1.0.0 | now | |
|---|--:|--:|--:|
| M instructions | 31.5 | **24.7** | −21% |
| ms | 2.81 (3.08) | **2.10** (2.27) | −25% |
| Symbols looked up | 1,063 | **727** | |
| Size, MB | 6.64 | **5.42** | |

1,205 command lines give the same output and exit codes as 1.0.0, one of them but for its milliseconds. macOS's curl takes 40.8 M and 6 ms.

## 2026-12-31: against everybody again, on the M3 Ultra (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2 to 7)

Two full passes, one after the other, nothing else of ours running, after a restart (53 UDP records in the kernel, 10,890 before it). A range is what the two passes gave. `Writeups/Comparisons-Plan-2026-12-30.md` has what was made fair first, and the losses.

### Whole programs

`./compare` (5 rounds, 25 for 13 bytes; the least of each), `./compare --check` before it: 143 commands, all right. macOS's curl 8.14.1 (LibreSSL), brew's 8.24.0 (OpenSSL), wget 1.25.0, xh 0.26.3, nscurl.
In the TLS rows everybody has AES-128-GCM and X25519, so that programs are compared and not ciphers. "As nginx ships it" leaves the choice to them: swurl then takes AES-128-GCM, brew's curl, wget, and nscurl AES-256-GCM, and macOS's curl ChaCha20-Poly1305, which suits it (2.3 s for 1 GB, not 5.8:
LibreSSL's AES is slow). **That's the row to quote for macOS's curl.**

Wall and CPU time, in seconds:

| | swurl | macOS's curl | brew's curl | wget | xh | nscurl |
|---|--:|--:|--:|--:|--:|--:|
| **HTTP/1.1** | | | | | | |
| GET, 13 bytes | **0.008–0.009** | 0.011 | 0.015 | 0.012 | 0.012 | 0.023 |
| 100 GETs, one connection | **0.017** | 0.025 | 0.029–0.030 | 0.022 | – | – |
| 1 GB to a file | **0.16–0.17**, 0.13 | 0.33–0.34, 0.28 | 0.31, 0.28 | 0.19, 0.17 | 0.17–0.19, 0.21 | 0.21–0.22, 0.30 |
| 1 GB to `/dev/null` | 0.17, 0.07 | **0.16**, 0.11 | 0.16–0.17, 0.11 | 0.16–0.17, 0.09 | 0.18, 0.16 | 0.20, 0.25 |
| 1 GB into a pipe | 0.19–0.20, 0.12 | 0.22–0.23, 0.16 | 0.23, 0.16 | **0.16–0.18**, 0.12 | 0.20, 0.20 | 0.22–0.23, 0.15 |
| 100 MB in small chunks | **0.07–0.08**, 0.02 | 0.07–0.08, 0.03 | 0.08, 0.04 | 0.08, 0.03 | 0.07–0.08, 0.04 | 0.09, 0.12 |
| 100 MB of gzip, decoded | **0.10**, 0.09 | 0.19, 0.18 | 0.20, 0.18 | 0.13, 0.11 | 0.33–0.34, 0.32 | 0.14, 0.12 |
| 1 GB uploaded | **0.16–0.17**, 0.15 | 0.52–0.53, 0.32 | 0.29, 0.27 | 0.56–0.57, 0.55 | 1.24–1.26, 1.66 | 0.16, 0.19 |
| 20 MB as a POST | **0.013–0.015**, 0.00 | 0.027–0.029, 0.01 | 0.032–0.033, 0.01 | 0.027–0.030, 0.01 | 0.037, 0.03 | 0.027–0.028, 0.00 |
| **TLS 1.3** | | | | | | |
| GET, 13 bytes | **0.009** | 0.011–0.012 | 0.016–0.017 | 0.018 | 0.031–0.032 | 0.025–0.026 |
| 100 GETs, one connection | **0.016–0.017** | 0.026 | 0.028–0.030 | 0.027–0.028 | – | – |
| 1 GB to `/dev/null` | **0.58–0.59**, 0.17 | 5.79, 5.77 | 0.61–0.63, 0.49 | 0.60, 0.53 | 0.61–0.63, 0.66 | 0.63–0.65, 0.80 |
| 1 GB to a file | **0.53–0.54**, 0.24 | 6.15–6.19, 6.12 | 0.63–0.67, 0.60 | 0.57–0.69, 0.54 | 0.58–0.69, 0.74 | 0.59–0.70, 0.81 |
| 1 GB uploaded | **0.47**, 0.24 | 7.42–7.43, 7.19 | 0.52–0.65, 0.41 | 0.83–0.86, 0.82 | 1.24–1.27, 1.73 | 0.49, 0.35 |
| **HTTP/2** | | | | | | |
| GET, 13 bytes | **0.009** | 0.012 | 0.016 | – | 0.031 | 0.025 |
| 100 GETs, one connection | **0.016–0.017** | 0.025–0.027 | 0.029–0.030 | – | – | – |
| 1 GB to `/dev/null` | **0.62–0.63**, 0.18 | 5.91–5.92, 5.89 | 0.65–0.66, 0.54 | – | 0.66, 0.95 | 0.66–0.67, 0.78 |
| 1 GB to a file | **0.59–0.60**, 0.25 | 6.38, 6.36 | 0.84, 0.81 | – | 0.68–0.69, 1.12 | 0.63–0.66, 0.81 |
| 20 MB uploaded | **0.02**, 0.00 | 0.16, 0.14 | 0.04, 0.02 | – | 0.06, 0.05 | 0.04, 0.02 |
| **HTTP/3** | | | | | | |
| GET, 13 bytes | **0.009** | – | 0.017 | – | – | 0.026 |
| 100 GETs, one connection | **0.018** | – | 0.030–0.031 | – | – | – |
| 1 GB to `/dev/null` | **1.06**, 0.28 | – | 1.16–1.17, 0.81 | – | – | 1.19–1.20, 1.52 |
| 1 GB to a file | **1.01–1.03**, 0.35 | – | 1.24–1.25, 1.05 | – | – | 1.17–1.18, 1.68 |
| 20 MB uploaded | **0.04**, 0.01 | – | 0.09, 0.04 | – | – | 0.06, 0.02 |
| **TLS as nginx ships it** | | | | | | |
| GET, 13 bytes | **0.009–0.010** | 0.012 | 0.017 | 0.018–0.019 | 0.032 | 0.026 |
| 1 GB to `/dev/null` | **0.57–0.58**, 0.17 | 2.31–2.33, 2.30 | 0.61–0.64, 0.51 | 0.63, 0.55 | 0.65–0.66, 0.69 | 0.66, 0.85 |
| 1 GB uploaded | **0.46–0.47**, 0.24 | 3.50–3.52, 3.30 | 0.68–0.70, 0.66 | 0.87–0.88, 0.85 | 1.25–1.26, 1.74 | 0.51–0.53, 0.37 |
| 1 GB to `/dev/null`, HTTP/2 | **0.61–0.62**, 0.18 | 2.40–2.41, 2.39 | 0.66–0.69, 0.56 | – | 0.69–0.71, 0.99 | 0.69–0.70, 0.81 |
| 1 GB to `/dev/null`, HTTP/3 | **1.05–1.06**, 0.28 | – | 1.15–1.19, 0.80 | – | – | 1.22–1.24, 1.55 |

Instructions:

| | swurl | macOS's curl | brew's curl | wget | xh | nscurl |
|---|--:|--:|--:|--:|--:|--:|
| **HTTP/1.1** | | | | | | |
| GET, 13 bytes | **47.9 M** | 56.6 M | 120 M | 92.6 M | 74 M | 129 M |
| 100 GETs, one connection | **61.4 M** | 96.9 M | 156 M | 118 M | – | – |
| 1 GB to a file | **1.07 G** | 3.13 G | 3.2 G | 1.51 G | 1.66 G | 1.94 G |
| 1 GB to `/dev/null` | **452 M** | 901 M | 917 M | 687 M | 973 M | 1.54 G |
| 1 GB into a pipe | **739 M** | 1.07 G | 1.14 G | 853 M | 1.21 G | 910 M |
| 100 MB in small chunks | **176 M** | 310 M | 358 M | 350 M | 282 M | 853 M |
| 100 MB of gzip, decoded | **1.07 G** | 1.87 G | 1.94 G | 1.39 G | 3.09 G | 1.39 G |
| 1 GB uploaded | 1.42 G | 2.45 G | 2.21 G | 4.43 G | 8.28 G | **1.33 G** |
| 20 MB as a POST | **69.6 M** | 162 M | 218 M | 172 M | 218 M | 159 M |
| **TLS 1.3** | | | | | | |
| GET, 13 bytes | **51.4 M** | 64.6 M | 131 M | 178 M | 440 M | 142 M |
| 100 GETs, one connection | **65.5 M** | 110 M | 168 M | 205 M | – | – |
| 1 GB to `/dev/null` | **3.05 G** | 74.6 G | 5.06 G | 5.72 G | 6.17 G | 7.88 G |
| 1 GB to a file | **3.75 G** | 78.4 G | 7.97 G | 6.93 G | 7.61 G | 8.57 G |
| 1 GB uploaded | **3.39 G** | 76.9 G | 4.71 G | 7.75 G | 10.7 G | 4.35 G |
| **HTTP/2** | | | | | | |
| GET, 13 bytes | **51.6 M** | 64.9 M | 131 M | – | 441 M | 143 M |
| 100 GETs, one connection | **67 M** | 115 M | 175 M | – | – | – |
| 1 GB to `/dev/null` | **3.14 G** | 75.5 G | 5.53 G | – | 8.56 G | 8.22 G |
| 1 GB to a file | **3.93 G** | 81.2 G | 10.6 G | – | 11.7 G | 9.3 G |
| 20 MB uploaded | **122 M** | 1.59 G | 274 M | – | 675 M | 280 M |
| **HTTP/3** | | | | | | |
| GET, 13 bytes | **52.4 M** | – | 132 M | – | – | 154 M |
| 100 GETs, one connection | **68.7 M** | – | 174 M | – | – | – |
| 1 GB to `/dev/null` | **4.07 G** | – | 7.95 G | – | – | 13.6 G |
| 1 GB to a file | **4.86 G** | – | 12.9 G | – | – | 15.6 G |
| 20 MB uploaded | **178 M** | – | 598 M | – | – | 330 M |
| **TLS as nginx ships it** | | | | | | |
| GET, 13 bytes | **52.1 M** | 65 M | 134 M | 180 M | 440 M | 144 M |
| 1 GB to `/dev/null` | **3.05 G** | 26.4 G | 5.64 G | 6.34 G | 6.84 G | 8.65 G |
| 1 GB uploaded | **3.41 G** | 28.6 G | 6.72 G | 8.28 G | 11.1 G | 4.97 G |
| 1 GB to `/dev/null`, HTTP/2 | **3.14 G** | 27.3 G | 6.11 G | – | 9.23 G | 8.99 G |
| 1 GB to `/dev/null`, HTTP/3 | **4.06 G** | – | 8.54 G | – | – | 14.3 G |

Peak memory, MiB: swurl 2.1–4.9; macOS's curl 2.9–44.1; brew's curl 3.4–44.5; wget 2.6–4.9; xh 4.0–108.5; nscurl 4.8–74.3.

- **swurl is first, or level, in every row but two.** wget is faster into a pipe: 0.18 s to 0.19 as medians of 20 in turns, with 15% more instructions; how two processes wait for each other decides it. 1 GB to `/dev/null` without TLS is nginx's speed, where the tools are within 5% (macOS's curl 0.16 to 0.17).
- **CPU time is where they differ**: with TLS swurl needs 0.17 s for 1 GB, wget 0.53, brew's curl 0.49, nscurl 0.80; over HTTP/3 0.28 to curl's 0.81.
- nscurl uploads without TLS as fast, with 6% fewer instructions. It leaves the certificate unchecked (`-k`), as before.

### In one process

`./turns` (3 rounds a pass): wall time in ms, then CPU time in ms of all threads. Bold is the least and what's within 2% of it. "(≥)": a server's process was busy for 85% or more of the time, so it's the server's speed, and clients differ by CPU only. Each column is a library's best way for the row (its threads, connections shared or not);
swurl's blocking client and its `AsyncClient` have one each.

| | swurl | … for tasks | libcurl (macOS) | libcurl (brew) | hyper | reqwest | ureq | h3 | URLSession | AsyncHTTPClient |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| **HTTP/1.1** | | | | | | | | | | |
| GET 13 B, new connections ×100 | **13.1–20.6** · **5.19** | 20.6–28.9 · 10.8 | 17.2–28.5 · 7.45 | 16.1–16.2 · 6.46 | 16.1–17.0 · 6.52 | 13.5–23.2 · 5.63 | 14.4–27.2 · 5.93 | – | 46.0–51.3 · 42.5 | 17.1–23.8 · 12.5 |
| GET 13 B ×1000 | **39.9–40.8** · **9.69** | 54.0–54.5 · 22.4 | 79.5–79.8 · 24.7 | 66.7–67.4 · 19.4 | 51.5–51.6 · 13.6 | 56.1–58.9 · 17.9 | 44.6–46.0 · 12.7 | – | 195 · 192 | 73.7–74.9 · 52.2 |
| GET 2 KB of JSON ×1000 | **43.7** · **10.4** | 57.4–57.7 · 23.8 | 81.5–84.1 · 26.0 | 68.5–74.7 · 20.0 | 54.3–55.7 · 14.5 | 58.6–59.7 · 18.7 | 47.2–47.7 · 13.8 | – | 208–210 · 202 | 78.4–80.6 · 53.7 |
| POST 1 KB ×1000 | **23.5–23.9** · **10.4** | 38.0 · 23.0 | 60.4–67.2 · 21.8 | 51.9–52.6 · 18.9 | 35.1–35.2 · 11.1 | 39.6–40.0 · 14.9 | 27.1–27.3 · 15.4 | – | 234–236 · 256 | 61.2–61.3 · 60.0 |
| GET 13 B, 16 at a time ×1600 (≥) | **18.0–20.6** · **15.2** | 23.6–24.8 · 31.1 | 32.9–33.6 · 63.8 | 32.4–33.1 · 46.0 | 25.3–25.4 · 25.9 | 18.6–21.4 · 17.4 | 25.4–26.0 · 40.2 | – | 138–139 · 295 | 33.9 · 192 |
| GET 100 MB (≥) | 14.0–14.2 · **7.28** | 14.2–17.1 · 13.0 | **13.2–13.4** · 8.03 | 13.5–13.7 · 8.17 | **13.1–13.6** · 7.99 | **13.3–13.4** · 8.14 | 13.7–14.2 · 8.67 | – | 14.6–18.3 · 21.1 | 14.1–14.2 · 12.7 |
| GET 100 MB, chunked (≥) | **77.1–78.8** · **23.8** | 79.9–80.5 · 49.4 | **76.9** · 41.4 | 79.0–79.8 · 39.8 | 79.8–80.0 · 34.5 | 80.0–80.4 · 34.7 | **77.9–79.4** · 24.9 | – | 79.7–80.7 · 121 | 79.1–79.3 · 57.6 |
| GET 100 MB, gzip | **79.5–80.0** · **79.2** | **79.6–80.1** · 83.1 | 139–144 · 139 | 140–141 · 139 | – | 294–295 · 294 | 295–296 · 294 | – | 98.5–98.9 · 98.5 | 251–252 · 251 |
| POST 100 MB | 14.6–15.6 · **14.5** | 14.6–14.9 · **14.6** | 43.6–44.5 · 25.0 | 21.8 · 21.7 | 14.9–15.3 · 14.8 | 15.0–15.8 · 14.9 | 16.0 · 15.9 | – | **12.8–12.9** · **14.5** | 14.6–14.8 · **14.5** |
| **TLS 1.3** | | | | | | | | | | |
| GET 13 B, new connections ×100 | 41.6–42.0 · **16.1** | 41.9–58.6 · 19.0 | 73.2–74.9 · 48.2 | 69.7–74.8 · 44.5 | 54.8–59.8 · 27.9 | 40.9–43.4 · 20.1 | **36.5–46.8** · 18.0 | – | 198–209 · 116 | 54.5–55.5 · 36.6 |
| GET 13 B ×1000 | **40.0–40.7** · **9.95** | 55.3–55.4 · 23.8 | 86.0–86.8 · 31.3 | 68.1–70.7 · 21.8 | 52.0–53.4 · 14.6 | 59.0–59.2 · 19.2 | 43.7–43.9 · 13.6 | – | 207–209 · 204 | 74.7–75.4 · 53.8 |
| GET 100 MB (≥) | **54.7–56.1** · **17.8** | **55.1–56.1** · 22.3 | 553–556 · 553 | 57.4–58.8 · 46.9 | **55.5–56.4** · 49.9 | **55.1–57.7** · 49.5 | **55.7–56.6** · 52.6 | – | 58.9–61.2 · 76.7 | 58.6–58.7 · 67.8 |
| POST 100 MB (≥) | **45.7–45.8** · **17.9** | **45.7–47.1** · 18.3 | 721–725 · 700 | 57.3–61.1 · 57.1 | **46.3–46.4** · 26.3 | **45.9–46.0** · 26.9 | 50.7–52.9 · 50.7 | – | **46.2–46.3** · 30.6 | 47.4–47.5 · 27.2 |
| GET 100 MB, as shipped (≥) | **54.8–56.2** · **17.5** | **55.0–55.9** · 22.3 | 220–221 · 219 | 61.2–61.3 · 49.7 | 58.6–58.7 · 52.8 | 58.2–58.9 · 52.5 | 59.6–60.1 · 57.1 | – | 63.2–63.7 · 81.7 | 58.3–60.2 · 67.3 |
| POST 100 MB, as shipped (≥) | **46.3–46.5** · **19.4** | **46.0–46.7** · **19.1** | 341–343 · 322 | 60.8–61.6 · 60.0 | 47.7–49.7 · 29.1 | 47.6–48.0 · 28.8 | 54.3–57.7 · 54.2 | – | 47.8–48.7 · 33.0 | 48.9–49.5 · 29.5 |
| **HTTP/2** | | | | | | | | | | |
| GET 13 B, new connections ×100 | **41.8–47.3** · **20.2** | – | 79.7–86.3 · 53.4 | 67.2–86.6 · 47.4 | 53.8–56.5 · 29.8 | 53.8–56.9 · 25.6 | – | – | – | – |
| GET 13 B, new connections by the server's doing ×100 | **36.1–37.3** · **14.9** | 40.7–41.6 · 19.4 | 80.7–84.0 · 51.8 | 72.9–81.1 · 45.2 | 53.6–59.2 · 28.7 | 40.5–41.9 · 20.4 | – | – | 206–218 · 129 | 56.4–63.2 · 39.9 |
| GET 13 B ×1000 | **43.0–43.7** · **12.4** | 57.8–58.3 · 25.8 | 97.8–99.0 · 36.3 | 79.6–81.7 · 29.2 | 58.0–58.2 · 18.0 | 61.2–61.5 · 21.2 | – | – | 217–228 · 208 | 90.3–91.2 · 68.8 |
| GET 2 KB of JSON ×1000 | **47.6–47.9** · **13.9** | 62.4–62.5 · 27.9 | 114–115 · 52.9 | 82.0–85.6 · 31.9 | 61.5 · 19.4 | 65.3–65.9 · 22.8 | – | – | 230–251 · 218 | 94.6–95.1 · 71.7 |
| GET 10 KB ×1000 | **48.8–49.6** · **13.2** | 63.7–64.3 · 27.1 | 158–159 · 96.5 | 83.0–83.4 · 30.6 | 65.6–65.7 · 21.9 | 69.2–70.2 · 25.2 | – | – | 223–234 · 209 | 98.9–100 · 83.6 |
| GET 100 KB ×200 | **23.1–23.4** · **7.50** | 26.3 · 11.3 | 156–160 · 126 | 28.4–28.5 · 14.9 | 26.0–26.2 · 14.7 | 26.6–26.7 · 15.4 | – | – | 60.6–61.6 · 56.9 | 38.8–39.3 · 36.1 |
| GET 500 KB ×100 (≥) | 39.7–39.8 · **13.0** | 41.8–42.0 · 16.3 | 299–300 · 282 | 38.4–39.1 · 26.4 | **37.0–39.7** · 29.5 | **37.7–39.5** · 30.3 | – | – | 57.0–57.5 · 58.9 | 45.2–45.6 · 49.4 |
| POST 1 KB ×200 | **13.2–13.3** · **4.64** | 15.5–15.6 · 6.87 | 24.7–24.8 · 11.1 | 20.4 · 8.48 | 16.0–16.2 · 5.61 | 16.8–16.9 · 6.29 | – | – | 56.3–56.5 · 61.1 | 24.1–24.4 · 19.5 |
| GET 13 B, 16 at a time ×1600 (≥) | **26.9–27.1** · **10.1** | **27.1** · 20.5 | 52.3–52.5 · 734 | 27.7–28.1 · 27.7 | 27.6–27.7 · 28.3 | **27.2** · 22.1 | – | – | 112 · 227 | 44.4–45.5 · 103 |
| GET 13 B, 100 at a time ×2000 (≥) | 33.0 · **13.2** | 33.3 · 27.2 | 63.1–63.7 · 49.4 | 33.9 · 33.8 | 34.0–34.1 · 21.9 | **31.7–32.8** · 26.2 | – | – | 136–140 · 272 | 56.0 · 347 |
| GET 2 KB of JSON, 16 at a time ×1600 (≥) | **28.4–28.6** · **12.5** | 29.0–29.1 · 24.1 | 50.8–51.3 · 560 | 30.3–31.0 · 30.3 | 29.5–29.6 · 31.6 | 29.6 · 25.3 | – | – | 115–116 · 240 | 49.0–49.8 · 102 |
| GET 2 KB of JSON, 100 at a time ×2000 (≥) | **34.9–35.0** · **16.2** | 36.1–36.3 · 32.4 | 75.2–75.9 · 2137 | 36.2–36.3 · 36.2 | 36.6–36.7 · 26.0 | 36.4–36.5 · 30.7 | – | – | 144–147 · 306 | 62.0–62.5 · 270 |
| GET 10 KB, 16 at a time ×1600 (≥) | **32.0–32.3** · **16.9** | **32.5–32.6** · 32.3 | 45.9–49.5 · 200 | **32.1–33.3** · 32.0 | **32.6–32.8** · 35.3 | **32.3–32.4** · 28.9 | – | – | 114–115 · 235 | 53.8–54.1 · 109 |
| GET 100 KB, 16 at a time ×320 (≥) | 25.1 · **12.5** | 24.9–25.1 · 17.1 | 37.3–38.4 · 240 | **24.3–24.8** · 23.6 | **24.8–25.1** · 21.8 | 24.9 · 25.3 | – | – | 33.6–34.7 · 64.3 | 30.4–31.7 · 47.2 |
| GET 500 KB, 16 at a time ×160 (≥) | 50.1–50.8 · **20.9** | 50.2–50.7 · 25.3 | 70.9–74.9 · 524 | **48.9–49.4** · 46.7 | **48.2–48.8** · 44.6 | **48.5–50.0** · 48.8 | – | – | 51.9–55.6 · 72.8 | 52.4–54.1 · 68.2 |
| GET 13 B under 30 fields ×1000 | **52.6–54.7** · **17.5** | 68.8–69.7 · 32.4 | 121–123 · 60.5 | 93.8 · 42.6 | 68.7–70.0 · 25.5 | 73.3–73.7 · 29.6 | – | – | 338–344 · 293 | 114–115 · 89.5 |
| GET 13 B under 30 fields, 16 at a time ×1600 (≥) | 31.1–31.2 · **18.7** | 31.7–31.9 · 31.1 | 46.5–47.9 · 162 | 37.7–38.6 · 90.6 | 32.2 · 29.3 | **29.8–30.8** · 29.4 | – | – | 205 · 348 | 73.3–74.1 · 122 |
| POST 1 KB, 16 at a time ×1600 (≥) | **24.2–24.3** · **10.4** | 29.1–29.4 · 23.1 | 64.3–65.1 · 675 | 34.7–39.2 · 34.4 | 37.1–39.1 · 26.4 | 39.8–40.7 · 31.0 | – | – | 137–139 · 314 | 73.1–73.8 · 125 |
| POST 100 KB, 16 at a time ×320 (≥) | **16.3–16.4** · **10.9** | 16.6–16.7 · 13.5 | 35.4–35.5 · 262 | 24.4–24.6 · 24.4 | 16.6 · 13.8 | **16.6–17.4** · 14.5 | – | – | 45.4–45.9 · 84.6 | 26.5–26.8 · 37.4 |
| GET 100 MB (≥) | **60.1–60.4** · **18.4** | 61.2–61.4 · 26.9 | 559–568 · 559 | 62.1–62.4 · 50.7 | **59.2–59.6** · 54.5 | **59.1–61.6** · 55.8 | – | – | 64.1–64.3 · 80.5 | 60.6–63.6 · 68.1 |
| GET 100 MB, as shipped (≥) | **61.7–62.0** · **17.8** | **60.6–62.3** · 26.9 | 226–227 · 226 | 64.7–65.5 · 54.0 | 63.9–64.0 · 59.8 | 62.7–63.2 · 59.6 | – | – | 67.4–68.3 · 85.1 | 61.9–62.0 · 70.1 |
| POST 20 MB (≥) | **7.61–7.66** · 4.45 | **7.65–7.77** · **3.97** | 146–147 · 140 | 15.4–16.7 · 12.9 | 8.86–8.95 · 6.24 | 8.95 · 6.24 | – | – | 12.5–12.7 · 10.6 | 10.3 · 7.52 |
| **HTTP/3** | | | | | | | | | | |
| GET 13 B ×1000 | **45.7–48.1** · **14.5** | 59.9–60.5 · 27.2 | – | 82.9–83.0 · 33.2 | – | 83.7–86.3 · 46.6 | – | 63.6–64.0 · 19.0 | 263–265 · 230 | – |
| GET 13 B, new connections ×100 | **39.5–39.8** · **15.5** | – | – | 78.2–83.0 · 49.3 | – | 73.7–75.6 · 43.4 | – | 60.8–62.6 · 31.6 | – | – |
| GET 13 B, new connections by the server's doing ×100 | **41.2–42.8** · **15.4** | 43.5–44.2 · 20.4 | – | 76.3–80.4 · 46.4 | – | 69.2–73.2 · 41.6 | – | 61.1–63.3 · 32.0 | – | – |
| GET 2 KB of JSON ×1000 | **48.5–49.2** · **15.3** | 63.5–64.8 · 28.6 | – | 89.3–90.7 · 37.5 | – | 97.5–98.8 · 52.4 | – | 66.9–68.3 · 21.6 | 282–283 · 245 | – |
| GET 10 KB ×1000 | **56.2–57.6** · **15.9** | 70.2–71.3 · 28.8 | – | 93.8–94.2 · 38.2 | – | 127–129 · 79.4 | – | 86.4–87.8 · 32.7 | 256–259 · 258 | – |
| GET 100 KB ×200 (≥) | **30.2** · **9.58** | 32.9–33.1 · 13.3 | – | 33.4–34.0 · 19.0 | – | 84.7–85.3 · 73.8 | – | 32.6–32.8 · 19.6 | 69.1–70.1 · 68.5 | – |
| GET 500 KB ×100 (≥) | **46.6–47.3** · **15.1** | 47.5–47.8 · 17.9 | – | 55.8–58.1 · 38.5 | – | 183–187 · 171 | – | 47.9–51.5 · 38.2 | 72.4–72.9 · 77.7 | – |
| POST 1 KB ×200 | **13.1–13.2** · **4.10** | 15.6–15.8 · 6.87 | – | 20.7–20.8 · 9.04 | – | 21.0–21.4 · 11.7 | – | 17.8–18.3 · 6.14 | 68.3–68.9 · 72.8 | – |
| GET 13 B, 16 at a time ×1600 (≥) | 26.7–27.1 · **5.84** | **22.0–22.1** · 17.5 | – | 25.4–25.6 · 22.8 | – | 24.7–25.1 · 15.6 | – | 24.8–24.9 · 6.55 | 139–140 · 268 | – |
| GET 13 B, 100 at a time ×2000 (≥) | **23.0–27.1** · **7.15** | 24.1–24.9 · 19.8 | – | 28.2 · 27.3 | – | 26.5–27.2 · 15.8 | – | 23.6–23.8 · 7.72 | 168–169 · 343 | – |
| GET 2 KB of JSON, 16 at a time ×1600 (≥) | **25.1–26.2** · **10.3** | 26.2–26.5 · 21.5 | – | 29.2 · 28.0 | – | 36.2–36.6 · 31.5 | – | 26.0–26.8 · 15.2 | 155–156 · 283 | – |
| GET 2 KB of JSON, 100 at a time ×2000 (≥) | 28.9–29.7 · **11.0** | **27.9–28.5** · 25.9 | – | 32.2–32.4 · 31.7 | – | 40.4–42.6 · 28.8 | – | **27.8–29.9** · 15.3 | 192–194 · 369 | – |
| GET 10 KB, 16 at a time ×1600 (≥) | **34.0** · **15.5** | 36.2–36.3 · 28.3 | – | 38.6–39.2 · 30.9 | – | 79.6–80.7 · 60.4 | – | 35.7–35.8 · 19.9 | 145–146 · 275 | – |
| GET 10 KB, 100 at a time ×2000 (≥) | **41.1–44.6** · **18.8** | 43.9–45.1 · 32.8 | – | 45.5–45.7 · 40.1 | – | 97.1–98.0 · 73.5 | – | 43.8 · 21.8 | 182–185 · 357 | – |
| GET 100 KB, 16 at a time ×320 (≥) | **30.6–31.4** · **12.4** | 31.4–32.3 · 17.4 | – | 35.1–36.0 · 27.6 | – | 116–119 · 103 | – | 33.6–33.7 · 26.1 | 46.3–46.5 · 75.7 | – |
| GET 500 KB, 16 at a time ×160 (≥) | **68.3–68.9** · **24.9** | **67.5–69.0** · 28.4 | – | 80.2–81.0 · 62.6 | – | 292–294 · 268 | – | 74.9–75.2 · 70.4 | 81.4–83.4 · 107 | – |
| POST 1 KB, 16 at a time ×1600 (≥) | **23.2–23.9** · **15.9** | 26.6–28.4 · 30.1 | – | 27.8–29.7 · 27.6 | – | 27.6–27.7 · 27.3 | – | **22.8–22.9** · 16.3 | 216 · 412 | – |
| POST 100 KB, 16 at a time ×320 (≥) | **22.5–22.6** · **20.2** | **22.3–22.4** · 22.9 | – | 79.0–81.6 · 76.9 | – | 156 · 155 | – | 106–109 · 105 | 67.9–68.5 · 108 | – |
| GET 100 MB (≥) | **85.1–87.1** · **25.7** | **85.7–88.5** · 30.9 | – | 96.0–98.5 · 64.8 | – | 372–373 · 342 | – | 95.3–96.6 · 78.5 | 94.2–96.5 · 121 | – |
| GET 100 MB, as shipped (≥) | **87.0–87.2** · **25.9** | **85.8–86.8** · 30.9 | – | 98.0–99.4 · 67.0 | – | 374 · 344 | – | 97.8–99.2 · 80.9 | 97.2–101 · 124 | – |
| POST 20 MB (≥) | **28.1–28.3** · **12.9** | **27.7–28.2** · **12.9** | – | 62.3–62.7 · 46.2 | – | 91.2–94.2 · 86.7 | – | 71.1 · 61.4 | 29.1–30.4 · 14.9 | – |
| GET 100 MB in datagrams of 1,452 B (≥) | **492–499** · **48.1** | **499–502** · 84.9 | – | 626–628 · 342 | – | 577–578 · 424 | – | 620–624 · 397 | 644–665 · 790 | – |
| POST 20 MB in datagrams of 1,452 B (≥) | 89.6–91.2 · 53.2 | **87.6–91.8** · **51.3** | – | 95.9–97.7 · **52.1** | – | 94.8–98.6 · 85.1 | – | 96.8–99.5 · 64.8 | – | – |

With 16 nginx processes, for the rows with many at a time (4 above):

| | swurl | … for tasks | libcurl (macOS) | libcurl (brew) | hyper | reqwest | ureq | h3 | URLSession | AsyncHTTPClient |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| **HTTP/1.1** | | | | | | | | | | |
| GET 13 B, 16 at a time ×1600 (≥) | **21.0–21.6** · 18.6 | 25.3–25.9 · 33.3 | 36.4–38.2 · 147 | 31.0–35.7 · 47.9 | **21.4–21.5** · **16.8** | 22.3–23.0 · 65.4 | 22.6–24.0 · 41.9 | – | 140–141 · 294 | 32.3–32.9 · 218 |
| **HTTP/2** | | | | | | | | | | |
| GET 13 B, 16 at a time ×1600 (≥) | **26.6–26.8** · **10.1** | 27.8–28.3 · 21.5 | 52.8–53.9 · 38.9 | 28.0 · 28.0 | 27.5–27.7 · 17.4 | **26.4–27.2** · 21.5 | – | – | 112 · 226 | 44.3–44.6 · 102 |
| GET 13 B, 100 at a time ×2000 (≥) | **32.9–33.3** · **13.0** | **33.1–33.4** · 27.3 | 61.9–63.0 · 47.8 | 33.8–33.9 · 33.7 | **33.1–33.9** · 21.1 | 33.8–33.9 · 28.0 | – | – | 141–142 · 277 | 56.1–57.0 · 332 |
| GET 2 KB of JSON, 16 at a time ×1600 (≥) | **28.4–28.6** · **12.5** | 29.2–29.4 · 24.3 | 51.6–53.1 · 713 | 29.9–30.5 · 29.9 | 29.5–29.7 · 31.9 | 29.3–29.5 · 25.2 | – | – | 115–116 · 241 | 48.9–49.2 · 101 |
| GET 2 KB of JSON, 100 at a time ×2000 (≥) | **35.0–35.2** · **16.2** | 35.8–36.0 · 32.0 | 74.2–74.9 · 2079 | **35.6–36.2** · 35.6 | **35.4–36.5** · 24.9 | 36.4 · 29.7 | – | – | 141–144 · 300 | 61.8–62.6 · 268 |
| GET 10 KB, 16 at a time ×1600 (≥) | 32.0–32.4 · **17.0** | 32.4–33.0 · 32.4 | 53.2 · 737 | 33.2 · 33.1 | 32.4–32.8 · 24.9 | **31.0–31.1** · 25.7 | – | – | 114–115 · 235 | 52.9–53.1 · 107 |
| GET 100 KB, 16 at a time ×320 (≥) | **18.6–23.9** · **13.3** | 25.0–25.4 · 17.1 | 29.8–36.7 · 243 | 20.3–23.5 · 33.0 | 25.1–25.2 · 21.8 | 25.0–25.1 · 23.0 | – | – | 33.8–34.2 · 64.2 | 30.2–30.5 · 46.7 |
| GET 500 KB, 16 at a time ×160 (≥) | **34.6–42.5** · **20.8** | 50.8–51.5 · 25.1 | 48.5–59.6 · 531 | 38.7–42.8 · 49.5 | 48.6–48.9 · 45.0 | 48.5–48.9 · 45.1 | – | – | 54.5–56.0 · 77.9 | 53.5–54.1 · 69.0 |
| GET 13 B under 30 fields, 16 at a time ×1600 (≥) | **30.9–31.0** · **18.3** | 31.8–32.0 · 31.0 | 49.4–53.2 · 527 | 36.0–37.8 · 120 | 32.1–32.3 · 29.2 | 31.8–32.4 · 31.1 | – | – | 204–205 · 341 | 72.8–73.7 · 124 |
| POST 1 KB, 16 at a time ×1600 (≥) | **24.6–24.7** · **10.4** | 28.0–28.2 · 22.6 | 65.0 · 606 | 35.0–36.0 · 34.9 | 35.8–37.7 · 26.1 | 39.3–39.8 · 30.9 | – | – | 137–138 · 315 | 72.7–73.1 · 125 |
| POST 100 KB, 16 at a time ×320 (≥) | **16.1–16.4** · **10.8** | 16.5–16.8 · 13.4 | 34.9–35.4 · 275 | 23.2–23.7 · 58.1 | 16.5–17.0 · 13.8 | 16.5–18.3 · 14.6 | – | – | 45.0–46.0 · 84.5 | 26.6–27.2 · 37.4 |
| **HTTP/3** | | | | | | | | | | |
| GET 13 B, 16 at a time ×1600 (≥) | 26.4–26.7 · **5.67** | **22.0–22.2** · 17.6 | – | 25.5–25.7 · 24.0 | – | 23.1–25.5 · 15.6 | – | 24.4–26.8 · 6.54 | 139–140 · 270 | – |
| GET 13 B, 100 at a time ×2000 (≥) | **22.9–23.0** · **7.15** | 24.3–24.8 · 19.8 | – | 27.9–28.1 · 26.9 | – | 26.8–26.9 · 15.1 | – | 24.1–24.4 · 8.01 | 168–169 · 344 | – |
| GET 2 KB of JSON, 16 at a time ×1600 (≥) | **24.4–24.7** · **10.5** | 26.1–26.5 · 21.6 | – | 29.1–29.2 · 26.9 | – | 36.5–36.8 · 32.6 | – | **24.8–25.2** · 15.3 | 156–157 · 290 | – |
| GET 2 KB of JSON, 100 at a time ×2000 (≥) | **25.7–26.1** · **10.3** | 27.9–28.3 · 26.0 | – | 32.4–33.5 · 31.6 | – | 39.9–41.5 · 29.5 | – | 27.3–28.3 · 15.2 | 192–194 · 366 | – |
| GET 10 KB, 16 at a time ×1600 (≥) | **34.1–34.6** · **15.7** | 36.1–36.9 · 28.5 | – | 38.7–38.9 · 30.6 | – | 77.6–77.7 · 59.0 | – | 35.6–35.8 · 20.0 | 146 · 277 | – |
| GET 10 KB, 100 at a time ×2000 (≥) | **41.5–41.6** · **19.6** | 44.3–44.4 · 32.9 | – | 45.4–45.5 · 39.6 | – | 96.8–98.2 · 72.9 | – | **41.9–44.5** · 21.0 | 181–182 · 355 | – |
| GET 100 KB, 16 at a time ×320 (≥) | **30.1–30.2** · **12.3** | 31.0–31.1 · 17.3 | – | 34.5 · 26.2 | – | 116–120 · 104 | – | 33.6–35.0 · 40.6 | 46.2–46.7 · 74.9 | – |
| GET 500 KB, 16 at a time ×160 (≥) | **68.5** · **24.5** | **68.8–69.5** · 28.5 | – | 79.6–80.2 · 60.9 | – | 288 · 330 | – | 73.9–74.9 · 60.1 | 81.8–82.8 · 106 | – |
| POST 1 KB, 16 at a time ×1600 (≥) | **23.3–23.6** · **16.0** | 26.2–26.8 · 29.7 | – | 27.6–27.8 · 27.4 | – | 27.7 · 27.4 | – | **23.0–23.4** · 16.5 | 214–216 · 412 | – |
| POST 100 KB, 16 at a time ×320 (≥) | **22.1–22.3** · **20.4** | **22.2–22.3** · 22.9 | – | 80.7 · 79.6 | – | 157–159 · 156 | – | 109 · 107 | 67.4–67.6 · 107 | – |

- **swurl's blocking client needs the least CPU time, or within 2% of it, in 59 of 60 rows**; the best of the others needs 1.5 times as much in the middle row, 2 to 3.8 in 18 of them, and 7.1 at the most (100 MB received over HTTP/3 in datagrams of 1,452 B: 48 ms against 342). The one it loses is 20 MB sent over HTTP/3 in small datagrams (53 ms, brew's libcurl 52).
- **By the clock it's first or level nearly everywhere a client decides.** The rows it seemed to lose narrowly were run again in turns, 9 rounds: 100 MB received (14.3 ms, hyper 14.0) and 500 KB over HTTP/2 (40.1, 39.9) are ties, HTTP/3 with 16 at a time is won (27.1, h3 29.2, reqwest 35.2), and so are new connections from tasks (14.4, AsyncHTTPClient 16.3).
- **100 MB sent without TLS is URLSession's**: 13 ms to 16. It uses more CPU time than wall time, so more than one thread; everybody on one takes the same.
- **Dashes** are what a client can't do, or didn't: URLSession fails with HTTP/3 when the server ends connections, and doesn't end 20 MB in small datagrams within 40 s (six rounds of six). reqwest's 100 new connections over HTTP/3 took more than 5 s in two rounds of the first pass, h3 on threads fell over a server's `H3_NO_ERROR` now and then.

## 2026-12-30: the wait for small responses, on the M3 Ultra (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 8)

Waking a thread takes longer here than on the M1 Max (3.5 µs for 2.8; `Tools/probes/results/M3-Ultra-2026-12-30`), so `-Z`'s wait over HTTP/2 was measured again, 9 runs in turn, least M cycles and wall time in ms against `./servers`' nginx on the
loopback interface:

| Longest wait | none | 0.1 ms | **0.2** | 0.3 | 0.5 |
|---|--:|--:|--:|--:|--:|
| 10,000 × 13 bytes, 50 at once | 428, 176 | 280, 171 | **241, 170** | 225, 168 | 198, 164 |
| 5,000 × 13 bytes, 8 at once | 226, 92 | 158, 96 | **142, 95** | 142, 94 | 143, 95 |
| 4,000 × 2 KB, 50 at once | 202, 79 | 167, 82 | **137, 80** | 120, 79 | 120, 79 |

It stays at 0.2 ms: more helps only where many are under way, and only the CPU. Not measured again here: which sockets HTTP/3 uses (`./choices`), and the windows, which follow the path.

## 2026-12-29: windows that follow the path (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4; other builds beside it, load 10 to 180)

A body's window is all of `bodyBufferSize` (1 MB), as it was. Once a long body's rate stands still, its server is told of less than was consumed, until 1.5 times what the path holds is outstanding, 256 KB at least (`ReceiveWindow`, Bytes). A small answer beside a download then waits a third as long on the poor path,
and bodies that fit the window take as long as before. Several downloads at once still queue the sum of what each may send. nginx's own `http3_stream_buffer_size` of 64 KB hides the matter, and costs HTTP/3 most of its rate: 6 to 7 Mbit/s on the far path, where 1 MB has 41.

A small answer beside a large body on one connection, median, and the body's Mbit/s; far's and near's a run of 40, poor's eight seeds of 15, with ranges over the runs. "Windows that grow" began at 256 KB, and were dropped for what they did to short bodies:

| Path | Protocol | Whole window | Windows that grow | Now |
|---|---|--:|--:|--:|
| poor (20 Mbit/s, 70 ms, 1% lost) | HTTP/2 | 584–599 ms, 12.4 | 182–188 ms, 11.4 | **172–198 ms, 11.3** |
| | HTTP/3 | 397–546 ms, 9.6 | 149–163 ms, 9.6 | **153–174 ms, 9.7** |
| far (50 Mbit/s, 70 ms) | HTTP/2 | 169 ms, 49.7 | 83–86 ms, 46.9 | **84–91 ms, 49.7** |
| | HTTP/3 | 87 ms, 40 | 81–82 ms, 45 | **79–82 ms, 49** (two of seven runs 34 and 39) |
| near (100 Mbit/s, 20 ms) | HTTP/2 | 84 ms, 99.5 | 25 ms, 97.6 | **25 ms, 99.1** (80 beside a build) |
| | HTTP/3 | 43 ms, 99.3 | 26 ms, 98.5 | **24 ms, 95.1** (77 beside a build) |

Bodies of 1 MB and 300 KB in turn on a warm connection, median of 20 (`./choices --scenario megabyte --scenario third`):

| Path | Protocol | 1 MB: whole window | Now | 300 KB: whole window | Now |
|---|---|--:|--:|--:|--:|
| far | HTTP/2 | 239 ms | 239 | 120 ms | 120 |
| | HTTP/3 | 332 ms | 334–363 | 146 ms | 146–149 |
| fast (200 Mbit/s, 70 ms) | HTTP/2 | 113 ms | 113 | 83 ms | 83 |
| | HTTP/3 | 163 ms | 164–165 | 83 ms | 83 |

(Another harness had 289 to 360 ms for 1 MB over HTTP/2 with windows that grow, where the whole one took 72 to 104: 70 ms there and back, no limit to the rate.)

The first 10 MB of a download, nothing beside it, medians of three runs of 3:

| | Whole window | Now |
|---|--:|--:|
| far, HTTP/2 | 47.2 Mbit/s | 47.6 |
| far, HTTP/3 | 29.1 | 30.3 |
| fast, HTTP/2 | 60.3 | 74.0 |
| fast, HTTP/3 | 54.8 | 69.8 |
| loopback, HTTP/2, instructions a request | 43,070 K | 39,455 K |
| loopback, HTTP/3 | 59,812 K | 59,141 K |

(All but the poor path was measured before the last change, that of the quiet body below, which touches nothing that isn't quiet for that long. The programs count what still comes after the 10 MB, too: less of it with less outstanding. Runs differ by 10 to 20% on far and fast.)

1.5 × rather than 2 × was chosen with the windows that grew (poor, 16 seeds, two interleaved rounds each): 190 and 189 ms against 202 and 201 over HTTP/2, 142 and 145 against 170 and 167 over HTTP/3, the bodies' rates the same within 4%.

A body that stays open and quiet (events) mustn't have the next one keep its target. Beginning anew after eight quiet round trips cost the poor path's HTTP/3 20 ms (177–226 against 157–174): what waits behind lost packets is quiet for as long. It's two seconds.

The command keeps its full windows: it has one body, mostly, and nobody waits beside it. WebTransport and WebSockets keep theirs too, from the same reasoning, not measured.

## 2026-12-29: `AsyncClient` for an app and its one backend

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4; `./choices` against `./servers`' nginx, 2 KB of JSON a request, on a quiet machine: here (loopback), near (20 ms there and back, 100 Mbit/s, by a relay), far (70 ms, 50 Mbit/s), and poor (70 ms, 20 Mbit/s, 1 of 100 packets lost). Medians, ms.

| | HTTP/1.1, 2 connections | 8 connections | HTTP/2 | HTTP/3, `.own` | `.handedOn` | `.sharedPerServer` | `.sharedByAll` |
|---|--:|--:|--:|--:|--:|--:|--:|
| here, one after the other | 0.068 | 0.067 | 0.073 | 0.081 | 0.081 | 0.085 | 0.129 |
| CPU each, µs | 27 | 25 | 31 | 32 | 31 | 37 | 68 |
| here, 100 at a time, each | 0.041 | 0.028 | 0.023 | 0.019 | 0.020 | 0.020 | 0.021 |
| CPU each, µs | 27 | 26 | 16 | 15 | 15 | 16 | 20 |
| near, 20 at once, connected | 207 | 63 | 24 | 24 | 24 | 24 | 25 |
| near, new client, first answer | 62 | 62 | 63 | 43 | 44 | 43 | 43 |
| near, new client, 20 at once | 246 | 105 | 102 | 85 | 85 | 85 | 85 |
| near, beside a download | 71 | 71 | 84 | 44 | 43 | 43 | 43 |
| far, new client, 20 at once | 854 | 356 | 353 | 286 | 286 | 286 | 286 |
| far, beside a download | 122 | 122 | 87 | 86 | 86 | 86 | 86 |
| poor, 20 at once, connected | 716 | 218 | 90 | 153 | 151 | 153 | 90 |
| poor, new client, first answer | 214 | 213 | 213 | 145 | 145 | 145 | 145 |
| poor, beside a download | 142 | 139 | 601 | 416 | 439 | 483 | 439 |

With sessions known and early data allowed the first answer comes in 41 ms over HTTP/2 and 22 ms over HTTP/3 (near), 142 and 73 (far), 143 and 77 (poor).

**The choice: one client, HTTP/2, HTTP/3 where the backend has it, `.own` sockets**, now `TransferOptions.api(http3:)`. How the UDP socket is come by makes no difference to anybody who waits, and `.sharedByAll` costs twice the CPU. HTTP/1.1 is as good only for one request at a time.
Its one win is the last row: on a network that loses packets, small requests beside a large download are better off on a connection of their own, whatever is spoken there. An app that downloads much there should give that a client of its own.

**Corrected later that day** (`../Writeups/Survey-2026-12-29.md`): the rows for the poor network say less than they seem to.

- **20 at once, 153 against 90 ms, is chance.** The relay loses the same packets every time (one fixed seed). With others each way has runs of about 90 and of about 150 ms, `.sharedByAll` and HTTP/2 too; which is better isn't known.
- **Beside a download, 416 and 601 ms are our receive window**: 1 MB (`bodyBufferSize`) waits in the slow link before the small answer. With 256 KB: 145 to 171 over HTTP/3 and 178 to 210 over HTTP/2, but less than half the download's speed on the far network. HTTP/3 shows it only as `./servers` gives nginx a buffer of 1 MB; with its default it's 78 to 103. So a client of its own for downloads treats the symptom; a window that follows the path is the cure: built since, above.

What was missing, before and after:

| | before | after | URLSession |
|---|--:|--:|--:|
| the network goes silent, near: the next answer, HTTP/3 | none in 20 s | 0.54 s | 6.93 s |
| the same, HTTP/3 on a shared socket | not measured | 0.55 s | |
| HTTP/2 | not measured | 0.69 s | 18.06 s |
| HTTP/1.1, 8 connections | not measured | 0.69 s | |
| first answer, near, HTTP/2 | | 65 ms | 73 ms |
| HTTP/3 | | 47 ms | 56 ms |
| CPU for it, HTTP/2 and HTTP/3 | | 1.7 and 2.9 ms | 8.5 and 10.3 ms |
| UDP blocked, HTTP/3 preferred: the second new client's first answer | 166 ms | 65 ms | 335 ms |

- The silent rows are of two samples each, and came out the same in every run since 0.55 s (far 0.65 s, over TCP 0.85 s). **Earlier runs had some of 1.6 s, and that was the measurement**: `./servers` had nginx load its configuration anew for each run, and for a while its old workers still got some of the packets of new QUIC connections. It's loaded only when it changed now.
- **A dead path cost 11 s with shared sockets**: the connection made in place of the one in doubt began on the same port, which was what the network had forgotten. A connection in doubt has the next one begin on another socket now, unless somebody else on it has heard something since.
- **Not measured**: TCP before. The first relay swallowed what it had acknowledged, so that was a server that hangs, which isn't doubted, not a dead path. Nothing of ours ended the wait there but the request's own limits.
- **Early data over HTTP/3 to nginx could hang on a network that loses packets**, in each run of 40 to 100 connections on the poor path, until the idle timeout ended it. Its ServerHello, 1,178 bytes with the hybrid key, takes two packets. If the second is lost, nginx (1.31.11) halves its window, to 2,400 bytes in its log,
  with 2,838 in flight, the certificate and the answer to the early data, which nobody can acknowledge without the ServerHello; and it doesn't send that again before there's room. Its pings, which ignore the window, only add to what's in flight. Without early data it didn't happen in 2,400 connections. A handshake with early data that hasn't ended a second, or eight round trips, after the server's first
  word is given up now, and the request made again without early data: 40 of 40 answers where runs had died before (`EndlessHandshakeBulkTests`).
- **What the watching costs**: 1.4 K instructions a request over HTTP/1.1, 1.3 K over HTTP/2 (under 1%), 0.3 K over HTTP/3. The command doesn't watch.
- **`.api`'s limit of a minute's silence had its price**: at 100 requests at a time over HTTP/2, 200 K instructions each instead of 125 K, as with any speed set all of them are looked at in every turn, and requests don't wait to leave together (which of the two cost what wasn't told apart). A least speed does neither now, and is looked at once a second: 126 to 127 K (HTTP/3: 159 against 156), and one after the other nothing that could be told from the noise.
- **`Allocations:Response` takes 5,132 K instructions**, 5,530 K before, against a limit of 5,485 K, which is 5,132 K now. Both ends were built anew: commit 5d5003c, where the limit is from, still has 5,485. By the disassembly, what was added since is spread thin: one to three instructions in most functions of `ResponseReader`, some twenty in its
  largest, and a few in `ByteBuffer`'s (its mark of how far it was ever filled). What each costs when it runs wasn't told apart. `ResponseReader.receive(_:handler:info:)`, called for each field, was mostly the call: it's inlined, and only fields with a known name go on to `observe`.

**After an independent review** (the same day): five defects in the first version that its tests had passed over, each with a test that fails without its fix. A request that was moved before its head had all left never ended. With `maximumIdleCount = 0` a new connection could be closed under its request. `.api`'s least speed ended
uploads that went slowly but steadily, as it counted what the system had taken. Requests that came during a doubt waited for the other connection though the old one had recovered. And a cancelled connection, or a failed TLS handshake, marked UDP as blocked for five minutes. A POST on a connection that was in doubt is never made again now.

Not measured: an app's real network, and a Mac that sleeps (the clock was only tested by setting it).

## 2026-12-28: One UDP socket for many connections

`ConnectionOptions.datagramSockets` has `.sharedPerServer` and `.sharedByAll` now, for every client that speaks QUIC but WebSockets'. All four ways measured with our own client, blocking and for tasks: `WebTransportComparison/RESULTS.md`, 23:45. **`.own` stays the default**: sharing for each server is as good as handing on for sessions in turn, costs threads up to twice the CPU
with several connections at once, and saves descriptors (1 for 1,000 sessions) and 4% of the memory. An own connection costs what it did: `Tools/check Bytes swurl` passed with every threshold and gate as it was (98 and 103 in Bytes, 5 here).

An independent review found seven defects that ten tests of whole connections had passed over: an error behind a datagram that nobody was told of (in two places), a server's last words lost when a neighbour's send failed, sockets kept for longer than five seconds, on paths that didn't work, and without a limit, and a pipe kept for every thread that had ever waited.
`SocketLineTests` has a test for each that can be shown without a connection; three fixes were taken out once to see theirs fail. 65 tests of sockets and WebTransport ran under Thread Sanitizer without a warning.

**Every run of `mise run test` left 80 UDP records in the kernel for good**, by connecting to `::1` over IPv6 where only 127.0.0.1 was listened at: macOS never frees a connected IPv6 UDP socket that was refused (`LESSONS.md`). That's what the 69,800 records were made of, or most of them. The servers listen at both now, or the tests ask for `-4`: 2 a run.

## 2026-12-28: A socket of its own again, or handed on by name

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, right after a restart. `ConnectionOptions.datagramSockets` chooses: `.own`, the default, or `.handedOn`, for the blocking client, the WebTransport clients, and now `-Z`'s `ParallelClient` and `AsyncClient` too.
It used to be handed on wherever TLS sessions are resumed. `socketUse` of a WebTransport client says what it got.

| Sessions/s in turn (CPU, µs), Rust's server | own | handed on |
|---|--:|--:|
| blocking, full handshakes | 1,085 (238) | 1,120 (228) |
| blocking, resumed | 1,116 (208) | 1,161 (199) |
| for tasks, full handshakes | 989 (345) | 1,018 (323) |
| for tasks, resumed | 1,032 (308) | 1,052 (292) |

- **2 to 4% more sessions, and 4 to 6% less CPU**, and nothing beyond what runs differ by with 8 servers in turn or 16 sessions at a time (`WebTransportComparison/RESULTS.md`, "Own, shared, or handed on"). For that every connection would come from one port, by which those on the way can link them; so it's not the default.
- Making, connecting, and closing a socket takes 1.6 + 4.1 + 2.1 µs. The three to four times below were a kernel with 69,800 records of closed sockets.

## 2026-12-28: A socket kept for the next connection

**All of this is what it was worth in a kernel with 69,800 records of closed UDP sockets.** After a restart making, connecting, and closing one takes 8 µs instead of 4.3 ms, and handing it on makes 2 to 5% more sessions a second: since then it's done only when asked for (above).

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4. **On a quiet machine: 119 to 121 sessions a second before, 390 to 700 now with a server in Rust, 125 to 127 and 403 to 699 with Go's, with TLS sessions resumed, as is swurl's default.** Without (`keepsSessions`) no socket is kept, and it's 124 and 131. (`WebTransportComparison/RESULTS.md` has the other clients, both ways.)
The table below is from before that, with other work beside it (load average 5 to 70): only what's in it may be compared, and ours resumed there while the others didn't.

A WebTransport session on a connection of its own spent 1.6 ms in `socket`, 1.7 in `connect`, and 1.0 in `close` (System Trace, which slows them too). Now a QUIC connection that ended well leaves its socket to the next one to the same server
(`SocketStore`; `ARCHITECTURE.md`): 220 sessions in turn make 3 sockets instead of 220.

300 sessions in turn (`WebTransportComparison`'s `setup`), a server of its own for each run, everyone in turn, medians of the runs:

| Server, runs each | Client | Sessions/s | CPU, µs | Instructions | p50, µs | p99, µs | Rate, against before |
|---|---|--:|--:|--:|--:|--:|--:|
| web-transport-quinn, 7 | before | 103 | 958 | 1.48 M | 7,248 | 19,671 | |
| | **after** | **308** | **333** | 1.40 M | 3,641 | 6,648 | **2.8** (1.4 to 3.6 by the round) |
| | web-transport-quinn, `current` | 91 | 2,455 | 8.09 M | 10,319 | 21,003 | 0.9 |
| webtransport-go, 7 | before | 133 | 854 | 1.28 M | 6,573 | 10,705 | |
| | **after** | **504** | **240** | 1.14 M | 1,280 | 4,038 | **3.9** (3.5 to 4.1) |
| | webtransport-go | 169 | 1,518 | 8.17 M | 5,362 | 12,139 | 1.3 |

- An earlier series of 9 rounds, without the other clients: 3.5 times (1.5 to 5.7) with the server in Rust, 3.6 (2.0 to 4.5) with Go's.
- "Before" was built from a copy of the tree of 19:53, "after" from the live one, in which others were changing Bytes and BytesCompression. That it's the socket was shown by one program that could do both, before anything was built: 3.5 times with it, 0.96 without.
- **Who closes first matters**: quinn's server closes the connection itself once a session is over, in 4 of 44 sessions before we did. Taken for a failure, that made a new socket each time; it counts as a good end now if we had said that we're done.
- **Not for `-Z` and `AsyncClient`** (until later that evening): a socket that an `EventQueue` watched is closed as before. Early data always goes from a new socket.
- **A kept socket that gets no answer** costs 150 ms, or twice the earlier connection's round trip if that's longer, then there's a second handshake beside the first.
- **Gates**: `./footprint`: a WebTransport connection takes what it did, 89 KB idle against 89, and 167 against 166 a tenth of a second after 256 KB (means of 8 runs each, in turn, every kind at once). That second row goes over its limit of 180 now and then on a busy
  machine, with (195) and without the change (183); by itself it's at 132 with both. All kinds at once, up to seven of nine ran into their 20 s, with the unchanged sources too: 3,600 connections with 1 MB each were more than the kernel had memory for (`netstat -m`: 14.9 million requests denied). It runs three at a time now: 20 of 20 rows pass, three times in turn, in 34 s, nothing denied (WebTransport 80 KB idle, 130 after 256 KB).
  Thresholds: 5 of 5 rows pass. `Allocations:Response` had gone from 5,485 to 5,538 K instructions, over its limit of 1%, with the `AsyncClient` below: `TransferError` had got a fifth word (`underlying`), and four are what a function throws in registers. Its two small
  members share a word now: 5,530 K. The limit stays.

## 2026-12-28: `AsyncClient`, HTTP for tasks

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4; `./servers`' nginx on the loopback interface; one run of `LibraryBenchmarks`, medians, no builds or tests beside it (load average 6). "swurl" is the blocking client, "tasks" is `AsyncClient`, AHC is AsyncHTTPClient on its default transport (Network.framework) and on NIO's POSIX one. CPU ms / wall ms:

| | swurl | **tasks** | AHC (POSIX) | AHC | URLSession |
|---|--:|--:|--:|--:|--:|
| HTTP/1.1, 1,000 × 13 B in turn | 12 / 51 | **27 / 70** | 66 / 103 | 111 / 128 | 242 / 285 |
| HTTP/1.1, 1,600 × 13 B, 16 at a time | 24 / 44 | **39 / 29** | 190 / 34 | 296 / 50 | 371 / 181 |
| HTTP/1.1, 100 MB down | 7.5 / 16 | **16 / 20** | 16 / 19 | 215 / 194 | 27 / 24 |
| HTTP/1.1, 100 MB up | 18 / 19 | **18 / 20** | 18 / 18 | 21 / 21 | 21 / 18 |
| TLS, 1,000 × 13 B in turn | 13 / 54 | **27 / 70** | 69 / 108 | 118 / 143 | 305 / 405 |
| TLS, 100 MB down | 20 / 72 | **37 / 82** | 80 / 86 | 307 / 242 | 97 / 94 |
| TLS, 100 MB up | 25 / 69 | **26 / 70** | 34 / 85 | 43 / 77 | 46 / 73 |
| HTTP/2, 1,000 × 13 B in turn | 14 / 54 | **29 / 72** | 99 / 139 | 149 / 161 | 247 / 318 |
| HTTP/2, 2,000 × 13 B, 100 at a time | 37 / 51 | **32 / 44** | 164 / 70 | 242 / 70 | 369 / 213 |
| HTTP/2, 100 MB down | 20 / 66 | **31 / 70** | 81 / 75 | 399 / 334 | 103 / 86 |
| HTTP/2, 20 MB up | 4.4 / 9.4 | **3.9 / 10** | 5.9 / 13 | 9.6 / 13 | 13 / 15 |
| HTTP/3, 1,000 × 13 B in turn | 16 / 160 | **45 / 248** | – | – | 417 / 967 |
| HTTP/3, 2,000 × 13 B, 100 at a time | 132 / 1,142 | **28 / 40** | – | – | 474 / 251 |
| HTTP/3, 100 MB down | 28 / 91 | **36 / 95** | – | – | 93 / 134 |
| HTTP/3, 20 MB up | 23 / 238 | **17 / 250** | – | – | 35 / 259 |

- **Small requests take about 40% of the CPU of AsyncHTTPClient's faster transport, or less**: a fifth with many at once. Large bodies over plain HTTP/1.1 are a draw with it: there the kernel's copy is nearly all of the work.
- **Against the blocking client a request from a task costs about 15 µs more CPU** in turn: the loop's thread is woken for it, and the task afterwards. With 100 at once it's as cheap or cheaper.
- **What group 4 costs the command**, 10,000 small requests by `-Z`, instructions, medians of 15 in turn: HTTP/1.1 856.0 → 862.1 M (+0.7%), HTTP/2 1,089 → 1,095 M (+0.6%), HTTP/3 704.1 → 711.6 M (+1.1%); cycles −1.3%, −0.9%, +0.8%. **The plan allowed 0.5%**: with held-back bodies alone it was +0.3%, 0,
  and +0.3%, and with bodies made on the way the sum is over it. Nothing is allocated for it; it's a larger `Upload` and `RequestBody` moved about, and a few releases of nothing a request. A boxed `BodySource` (an `indirect` case) was no better: +0.7% again over HTTP/1.1.
- **Gates**: `Tools/check` for Bytes, HTTPBytes, swurl, swerf, swing: tests, 114 codegen gates, 209 threshold rows; `./footprint` and `./footprint --work` within their limits.

## 2026-12-28: after the second review (`Writeups/Network-Survey-2026-12-28.md`)

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4; `./servers`' nginx on the loopback interface.

**Whole programs, before (`fed4308`) and after, in turn, on a quiet machine** (`Tools/compare-runs`; least of so many rounds). The work was on WebSockets, WebTransport, and correctness; for the command nothing was to change, and nothing did beyond the noise:

| | Rounds | Wall, before → after | Instructions | Cycles |
|---|---|---|---|---|
| 13 B, HTTP/1.1 | 25 | 9 → 9 ms | 48.3 → 48.2 M | 16.7 → 16.8 M |
| 13 B, TLS | 25 | 10 → 10 ms | 52.3 → 52.4 M | 18.8 → 19.0 M |
| 100 × 13 B in turn, HTTP/2 | 15 | 21 → 21 ms | 63.2 → 63.4 M | 27.9 → 27.4 M |
| 2,000 × 13 B, `-Z`, HTTP/2 | 10 | 50 → 50 ms | 242 → 242 M | 87.6 → 87.6 M |
| 100 × 13 B in turn, HTTP/3 | 15 | 25 → 25 ms | 64.9 → 65.1 M | 29.8 → 28.8 M |
| 2,000 × 13 B, `-Z`, HTTP/3 | 10 | 61 → 63 ms | 223 → 223 M | 74.0 → 75.4 M |
| 1 GB, HTTP/1.1 | 5 | 157 → 159 ms | 404 → 402 M | 220 → 223 M |
| 1 GB, TLS | 5 | 605 → 604 ms | 3.01 → 3.01 G | 599 → 598 M |
| 1 GB, HTTP/2 | 5 | 640 → 631 ms | 3.09 → 3.09 G | 617 → 617 M |
| 1 GB, HTTP/3 | 3 | 1,062 → 1,093 ms | 3.98 → 3.98 G | 893 → 895 M |

**HTTP/3, 100 small requests at a time: groups of 25** (`ParallelClient.settle`). When 100 responses came together, all 100 were seen to before the next requests left: the server waited for us, then we for the server. Now requests leave after every 25. 2,000 requests on one connection, wall time in ms, quiet machine:

| Group | Runs | Least | 10% | 25% | Median | 75% |
|---|---|---|---|---|---|---|
| all 100, as before | 300 | 33.6 | 35.4 | 37.2 | 44.9 | 50.0 |
| 50 | 300 | 28.8 | 32.3 | 34.7 | 37.4 | 41.3 |
| 25 | 300 | 28.6 | 30.9 | 32.7 | 34.2 | 36.7 |
| 8 | 300 | 28.6 | 29.3 | 30.4 | 31.6 | 34.2 |
| Second run: 25 | 450 | 28.5 | 31.0 | 33.2 | 36.6 | 42.6 |
| 16 | 450 | 28.7 | 30.6 | 32.3 | 35.7 | 41.3 |
| 12 | 450 | 27.9 | 30.0 | 31.8 | 35.9 | 41.5 |
| 8 | 450 | 28.2 | 29.7 | 31.4 | 35.6 | 40.2 |
| 4 | 450 | 27.7 | 30.0 | 31.8 | 36.3 | 42.6 |

A quarter less at the median. From 25 down the difference is within what the two runs of 25 are apart, so 25 stays. `h3` (Rust) beside it with `./turns`: 149–152 M instructions to swurl's 102–103 M (31% fewer), CPU 9.7–26 ms to 8.3–10 ms. Two rounds' wall medians were 48 and 93 ms for swurl, 45 and 205 ms for `h3`: they say nothing.

**What each change did:**

| Change | Before | After |
|---|---|---|
| A message to all of a loop's WebSockets, compressed (`sendToAll`), instructions a peer | 61,840 | ~18,450 |
| The hexadecimal column of `--trace`, 10 MB, instructions for the program | 26.9 G | 1.46 G |
| A second `wss` connection to a server, instructions, against one without a shared session | 100% | 16–39%; 67% with `-k` |

- **Sessions, roots, and checked chains are shared** between WebSockets and WebTransport sessions of a process (`ConnectionContext.shared`); a `Client` has its own, as a `URLSession` does. `context:` keeps them apart. With a revocation list nothing is resumed: a resumed connection is never asked about its certificate.
- **Gates that are new**: `./footprint --work` (`work.tsv`): instructions for a WebSocket message there and back (16 B: 2,010–2,110, limit 2,210; 1 KB: 5,110–5,140, limit 5,620) and for a broadcast's peer (limit 20,300). In `footprint.tsv` the limits of a WebTransport session went from 130 to 105 KB idle, and from 215 to 180 KB after 256 KB.

## 2026-12-28: with Rust 1.101, libngtcp2 1.27.1, and curl 8.24.0

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4, nothing else running: `mise run libraries lib-1228`, and `./compare h3-small h3-many h3-null h3-file h3-upload`. Rust's clients were built again with everything current (hyper, reqwest, ureq,
quinn, `h3`; tokio 1.55.1).

**In one process**, instructions and (new) cycles, swurl's divided by the best Rust client's:

| HTTP/1.1 | Instr. | Cycles | HTTP/2 | Instr. | Cycles | HTTP/3 | Instr. | Cycles |
|---|--:|--:|---|--:|--:|---|--:|--:|
| 13 B | 0.71 | 0.70 | 13 B | 0.72 | 0.71 | 13 B | 0.51 | 0.63 |
| 2 KB | 0.66 | 0.64 | 10 KB | 0.64 | 0.60 | 10 KB | 0.50 | 0.52 |
| POST 1 KB | 0.76 | 0.66 | 100 KB | 0.57 | 0.53 | 100 KB | 0.43 | 0.39 |
| 100 MB | 0.83 | **1.17** | 100 MB | 0.48 | 0.31 | 100 MB | 0.45 | 0.16 |
| chunked | 0.90 | 0.99 | POST 20 MB | 0.73 | 0.71 | POST 20 MB | 0.14 | 0.11 |
| gzip | 0.30 | 0.35 | 13 B, 16 at once | 0.64 | 0.51 | 13 B, 16 at once | 0.66 | 0.77 |
| POST 100 MB | 0.89 | **1.04** | 13 B, 100 at once | 0.66 | 0.55 | 13 B, 100 at once | 0.68 | 0.81 |
| 13 B over TLS | 0.68 | 0.61 | 10 KB, 16 at once | 0.68 | 0.62 | 10 KB, 16 at once | 0.41 | 0.29 |
| 100 MB over TLS | 0.56 | 0.38 | 100 KB, 16 at once | 0.62 | 0.61 | 500 KB, 16 at once | 0.44 | 0.31 |

- **swurl needs the fewest instructions of everybody in all rows but one**: a POST of 100 MB over HTTP/1.1, where AsyncHTTPClient on POSIX sockets needs 3% fewer. No Rust client gained on it since yesterday; the new curl and libngtcp2 didn't either.
- **By the clock** this run had swurl behind for 100 MB over plain HTTP/1.1 (20 ms; ureq and both libcurls 14, reqwest and hyper 15), and that POST (19 ms to 17). **It isn't**: what these take on the loopback interface drifts by half within seconds, and in that run each client's rows ran together. Taken in turn
  (`./turns`, a process each, medians of the same day): 100 MB down swurl 14 to 19 ms, ureq 15 to 21, brew's libcurl 14, swurl in about 25% fewer cycles than ureq; up, swurl 22, AsyncHTTPClient on POSIX sockets 22, ureq 21 to 29. `h3` *is* faster for 13 B 100 at once (29%, in 23% more cycles).
- `h3`'s downloads at several streams at once took more instructions than yesterday (10 KB, 16 at once: 231 M → 368 M); their counts depend on how many datagrams come together, and vary most of all rows.

**Whole programs over HTTP/3**, the least wall time of the runs, instructions, and cycles:

| Case | swurl | curl 8.24.0 | nscurl |
|---|--:|--:|--:|
| `h3-small` (25 runs) | **20 ms**, 53.7 M, 22.4 M | 31 ms, 133 M, 49 M | 43 ms, 155 M, 73 M |
| `h3-many` | **47 ms**, 68.9 M, 34 M | 120 ms, 179 M, 84 M | – |
| `h3-null` | **1.14 s**, 3.94 G, 0.96 G | 1.17 s, 6.57 G, 1.90 G | 1.26 s, 10.1 G, 3.91 G |
| `h3-file` | **1.15 s**, 4.78 G, 1.40 G | 1.59 s, 12.5 G, 3.85 G | 1.37 s, 11.5 G, 4.58 G |
| `h3-upload` | **132 ms**, 169 M, 62 M | 720 ms, 632 M, 269 M | 159 ms, 353 M, 144 M |

## 2026-12-27: what a connection costs in memory (`./footprint`)

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4. KB of the process's physical footprint for each of 300 connections (WebTransport: 100) that have echoed a message of 100 bytes, and again after 1 MB each
way. *Held* is what the program still has allocated six seconds later: `malloc` keeps the pages of the rest for whoever comes next.

| | idle, before | now | after 1 MB, before | now |
|---|--:|--:|--:|--:|
| a loop's peer, server | 4.5 | **1.4** | 15.9 | **7.0** |
| the same, compressed without history | | 2.1 | | 8.9 |
| a loop's peer, client | 6.1 | **3.4** | 1,054 | **4.2** |
| the same with TLS | 68.8 | **9.9** | 1,292 | **80** |
| blocking client | 20.6 | 20.2 | 2,102 | 2,101 |
| the same with TLS | 81.3 | **58.9** | 192 | 172 |
| `AsyncWebSocket` | 21.2 | 20.9 | 2,109 | held: **3.2** |
| the same with TLS | 82.1 | **59.6**, held: 7.6 | 598 | held: **7.5** |
| WebTransport | 280 | **104** | | 179 (a tenth of them, after 256 KB) |

What did it, by what it saved: buffers lent among a loop's peers and a client's kept connections instead of owned (TLS' three, 49 KB a connection); a handshake's buffers given up at its end; memory above 256 KB taken from
and returned to the system; what only a handshake needs in memory of its own that goes with it (TLS 7.8 KB → 1.9, QUIC 24.8 → 10.6); DEFLATE's coders shared (66 KB for a pair). A blocking client alone has nobody to lend to,
and frees only when it's called: its row is what it was. The limits in `footprint.tsv` follow these numbers.

What it costs, old program (`5d5003c`) and new in turn: a request over TLS on a kept connection takes about 1,000 more instructions of 70,000 to 111,000 (1%; 2,000 until the last connection kept its buffers), with no difference in time; plain HTTP/1.1 and HTTP/3 take
what they took. WebSockets and WebTransport: the comparisons' `RESULTS.md`.

## 2026-12-27: a request's head, after `HTTPURL` changed

A URL of up to 64 bytes keeps them in itself now, so each read of a part first asks where they are: writing a request's head went from 2,825 instructions to 2,929 (`Allocations:Request_head`, a thousand
a row), and the gate said so. The value of `Host` is now copied in one piece (`HTTPURL.hostWithPort`) instead of measured and then written in parts: 2,890. A field (name, value, line end) is one append
instead of three: **2,662**. Reading a response went from 5,961 to **5,485** with HTTPBytes' new scanner. Both gates are lowered to that. They had no tolerance, and failed on a difference of 0.01% one way or the
other: they have 1% now.

## 2026-12-27: against Rust's clients in one process

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4, against `./servers`' nginx on the loopback interface. `Benchmarks` has them beside libcurl, URLSession, and AsyncHTTPClient (`Benchmarks/Rust`, behind a C interface): hyper, reqwest, and ureq for
HTTP/1.1 and HTTP/2; hyperium's `h3` on quinn, and reqwest, for HTTP/3. quinn is tuned (a receive buffer of 4 MB, windows of 32 and 64 MB, datagrams of 9,216 bytes, as swurl's own on this interface), reqwest has its defaults.

Instructions, swurl's divided by the best Rust client's: less than 1 is less work.

| HTTP/1.1 | | HTTP/2 | | TLS | |
|---|--:|---|--:|---|--:|
| 13 B | 0.69 | 13 B | 0.69 | 13 B | 0.68 |
| 2 KB | 0.68 | 10 KB | 0.62 | 100 MB | 0.55 |
| POST 1 KB | 0.71 | 100 KB | 0.60 | POST 100 MB | 0.79 |
| 100 MB | 0.90 | 100 MB | 0.49 | | |
| chunked | 0.86 | POST 20 MB | 0.73 | | |
| gzip | 0.30 | 13 B, 16 at once | 0.65 (hyper) | | |
| POST 100 MB | **1.22** | 13 B, 100 at once | 0.69 (hyper) | | |

HTTP/3, millions of instructions for the whole row:

| Case | swurl | `h3` | | Case | swurl | `h3` |
|---|--:|--:|---|---|--:|--:|
| 13 B | 90 | 177 | | 13 B, 16 at once | 79 | 121 |
| 2 KB | 106 | 239 | | 13 B, 100 at once | 104 | 148 |
| 10 KB, 1,000 times | 159 | 318 | | 10 KB, 16 at once | 151 | 231 |
| 100 KB | 104 | 184 | | 100 KB, 16 at once | 137 | 235 |
| 500 KB | 210 | 332 | | 500 KB, 16 at once | 303 | 530 |
| 100 MB | 366 | 888 | | POST 1 KB, 16 at once | 141 | 193 |
| POST 1 KB | 30 | 51 | | POST 100 KB, 16 at once | 182 | 1,052 |
| POST 20 MB | 106 | 671 | | | | |

A 100 MB download over HTTP/3 takes swurl 114 ms and `h3` 704.

Where a Rust client is ahead: ureq's wall time for 100 MB over HTTP/1.1 (16 ms to 22; in turn there is no such difference: 2026-12-28), and `h3`'s for 13 B 100 at once (47 ms to 50) and for POST 1 KB, 200 times (56 ms to 70). A POST of 100 MB over HTTP/1.1 takes swurl more instructions than
the best Rust client and less CPU time (17 ms to 19) and wall time (17 ms to 21).

## 2026-12-26: many small responses at once, and certificates checked once

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4, the release program before and after in turn, against `./servers`' nginx on the loopback interface, with other builds running. Least instructions, cycles, and wall time of 5 or 7 runs.

`-Z` over HTTP/2 waits for a few small responses together, 0.2 ms at most (`ARCHITECTURE.md`):

| Case | M instructions | M cycles | Wall, ms |
|---|--:|--:|--:|
| 10,000 × 13 bytes, 50 at once | 1,230 → 1,020 | 627 → **399** | 253 → 233 |
| 5,000 × 13 bytes, 16 at once | 630 → 531 | 276 → **200** | 120 → 116 |
| 5,000 × 13 bytes, 8 at once | 636 → 534 | 273 → **201** | 123 → 122 |
| 4,000 × 2 KB, 50 at once | 637 → 520 | 291 → **202** | 114 → 109 |
| 3,000 × 10 KB, 50 at once | 623 → 583 | 223 → 210 | 86 → 85 |
| 200 × 500 KB, 16 at once | 506 → 509 | 167 → 168 | 103 → 109 |
| 2,000 × 13 bytes, 4, 2, 1 at once | 294, 293, 333 → 294, 288, 332 | 135, 141, 166 → 137, 139, 166 | 65, 99, 138 → 64, 98, 141 |
| 3,000 × 13 bytes, HTTP/1.1; HTTP/3 | 474; 320 → 449; 320 | 244; 105 → 240; 108 | 68; 63 → 69; 65 |

A first version counted a wait that had brought everything as expired too if using it took longer than the wait may last, and so turned itself off on a busy machine (a review's counters: 35 to 42 times in 10,000 requests, against 3 to 6 that did expire).

Through a relay that holds everything back for 0.5 ms each way, 1,000 × 13 bytes, 8 at once, 31 runs in turn with a second copy of the old program as the control: 244.6, 246.3 (the control), and 245.3 ms (medians). Waits of 0.1 ms saved half as much; 0.3 ms no more than 0.2 but for the
smallest responses.

A chain of certificates that was found good isn't checked again for five minutes. Against a server that gives no tickets, so that each of 500 connections has a whole handshake (one signature to check in its chain, P-256; public servers have two or three):

| Case | M instructions | M cycles |
|---|--:|--:|
| one after another | 1,070 → **798** | 457 → 373 |
| 8 at once | 1,150 → **928** | 636 → 630 |
| a single connection | 50.1 → 50.4 | 19.6 → 19.6 |
| the same with `-k`, nothing to check | 49.1 → 49.4 | 18.6 → 18.7 |

The 0.3 M more of a single one is launching: the program has another 16 KB. The check is what it was (1.0 M).

## 2026-12-24: TLS downloads in batches, and less work a request

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4, the release program before and after in turn, against `./servers`' nginx on the loopback interface. Least instructions and cycles of 5 runs (`-Z` × 8: 15), median wall time, largest peak memory. The wall time varies by 20% and more.

| Case | M instructions | M cycles | Wall, ms | Peak, MiB |
|---|--:|--:|--:|--:|
| 1 GB, HTTP/1.1 with TLS | 4,058 → 3,031 | 1,510 → **671** | 970 → 860 | 2.7 → 3.2 |
| 1 GB, HTTP/2 | 4,317 → 3,157 | 1,605 → **704** | 1,070 → 970 | 2.8 → 3.3 |
| 100 MB, HTTP/2 | 481 → 362 | 184 → **92** | 120 → 100 | 2.8 → 3.3 |
| 100 MB in chunks, HTTP/1.1 with TLS | 469 → 354 | 163 → **85** | 130 → 120 | 2.6 → 3.2 |
| `-Z`, 8 × 100 MB, HTTP/2 | 3,467 → 2,533 | 1,078 → **543** | 760 → 670 | 2.9 → 3.3 |
| `-Z`, 8 × 100 MB, HTTP/1.1 with TLS | 2,641 → 2,367 | 677 → **530** | 470 → 410 | 4.3 → 8.1 |
| 100 × 500 KB, HTTP/2 | 263 → 232 | 84 → **65** | 50 → 50 | 2.8 → 2.8 |
| 1,000 × 13 bytes, HTTP/1.1 without TLS | 133 → 131 | 59 → 57 | 60 → 60 | 2.4 → 2.4 |
| 1,000 × 13 bytes, HTTP/2 | 160 → 155 | 69 → 69 | 60 → 60 | 2.7 → 2.7 |
| 1,000 × 13 bytes under thirty fields, HTTP/2 | 226 → 205 | 87 → 83 | 70 → 70 | 2.7 → 2.8 |
| 1,000 × 13 bytes, HTTP/3 | 165 → 159 | 93 → 97 | 190 → 190 | 3.1 → 3.1 |
| `-Z`, 1,000 × 13 bytes, HTTP/3 | 140 → 130 | 49 → 44 | 30 → 30 | 5.1 → 5.1 |
| `-Z`, 1,000 × 1 KB up, HTTP/2 | 148 → 140 | 55 → 53 | 30 → 30 | 3.1 → 3.1 |
| 300 requests with `-c`, no cookies | 774 → **90** | 226 → **37** | 80 → 20 | 2.4 → 2.4 |
| 300 requests with `-c`, another cookie each time | 809 → 812 | 236 → 239 | 100 → 100 | 3.0 → 3.0 |
| 300 requests with `--hsts` | 798 → **108** | 233 → **48** | 90 → 30 | 2.8 → 2.7 |

**On links slower than loopback** the gain is larger: there the client woke for nearly every segment. HTTP/2 through a relay that paces the server's bytes, a second's worth (400 and 1,200 MB/s with waits half as long as they are now; 1 GB at the latter):

| Speed | M cycles | Context switches | Wall, s |
|---|--:|--:|--:|
| 3 MB/s | 86 → 84 | 2,080 → 2,080 | 1.01 → 1.01 |
| 12 MB/s (100 Mbit/s) | 159 → **108** | 8,304 → 3,867 | 1.01 → 1.01 |
| 40 MB/s | 236 → **78** | 11,248 → 8 | 1.01 → 1.01 |
| 110 MB/s (1 Gbit/s) | 315 → **129** | 10,908 → 5 | 1.01 → 1.01 |
| 400 MB/s | 1,326 → **331** | 28,769 → 7 | 1.13 → 1.01 |
| 1,200 MB/s | 2,880 → **810** | 57,415 → 6 | 2.26 → 1.71 |

- **What did it**: a wait for what comes in a millisecond (`ReceiveBatching`), and 256 KB buffers for downloads over 1 MB. The larger buffer alone gains almost nothing.
- **Heads as text only for who shows them** and references that aren't weak: 3 to 9% of the instructions of small requests over HTTP/2 and HTTP/3. HTTP/1.1's are text anyway.
- **Certificates checked side by side** (`-Z`, 600 new connections, 9 runs, median): 0.44 → 0.25 s on one server, 0.67 → 0.54 s on another, with a wide spread (0.10 to 0.89 s). To 16 hosts on the internet at once a handshake took 41 ms before and after.
- **Memory**: an HTTP/1.1 connection with a large download has 0.5 MB, until it's idle.

## 2026-12-24: HTTP/3, one request at a time and many

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4, `LibraryBenchmarks` against `./servers`' nginx while other work ran: judge by instructions. CPU time in ms, M instructions.

| One at a time | swurl before | swurl | libcurl (brew) | URLSession |
|---|--:|--:|--:|--:|
| 1,000 × 13 bytes | 20.2, 146 | **12.8, 93** | 33.3, 218 | 327, 1,919 |
| 1,000 × 2 KB | 22.5, 172 | **21.3, 152** | 43.6, 269 | 434, 2,089 |
| 1,000 × 10 KB | 32.1, 215 | **26.7, 190** | 53.6, 304 | 610, 2,094 |
| 200 × 100 KB | 15.6, 126 | **11.5, 106** | 22.7, 156 | 115, 554 |
| 100 × 500 KB | 33.3, 250 | **20.5, 200** | 38.4, 296 | 114, 578 |
| 100 MB down | 57.0, 478 | **39.3, 380** | 65.6, 559 | 117, 899 |
| 20 MB up | 15.5, 122 | **12.9, 110** | 68.9, 482 | 25.3, 181 |
| 100 new connections | 58.9, 328 | **62.4, 331** | 149, 1,039 | |

Wall time, least: 100 MB down 106 ms (before 110; curl 112, URLSession 113); 20 MB up 60 (66; 387, 145). (The first row has `StaysInPlace`, below; the others were measured before it.)

| Many at a time | swurl's loop | swurl's threads | libcurl (brew, multi) | URLSession |
|---|--:|--:|--:|--:|
| 1,600 × 13 bytes, 16 at once | **7.8, 86** | 44, 150 | 46, 239 | 541, 2,580 |
| 2,000 × 13 bytes, 100 at once | **9.5, 117** | 69, 200 | 26, 296 | 471, 3,114 |
| 1,600 × 2 KB, 16 at once | **12.7, 120** | 40, 175 | 41, 304 | 451, 2,747 |
| 2,000 × 2 KB, 100 at once | **14.8, 156** | 75, 291 | 53, 574 | 492, 3,412 |
| 1,600 × 10 KB, 16 at once | **15.1, 154** | 51, 248 | 44, 410 | 404, 2,596 |
| 2,000 × 10 KB, 100 at once | **19.8, 203** | 81, 375 | 36, 412 | 500, 3,280 |
| 320 × 100 KB, 16 at once | **12.9, 131** | 22, 150 | 21, 228 | 107, 709 |
| 160 × 500 KB, 16 at once | **25.7, 300** | 31, 307 | 51, 516 | 115, 823 |
| 1,600 × 1 KB up | **21.8, 145** | 69, 240 | 52, 406 | 609, 3,265 |
| 320 × 100 KB up | **19.6, 184** | 45, 215 | 118, 1,105 | 151, 941 |

- **Over distance** (a relay with delay and a queue), 20 MB up, seconds before / now / curl: 100 ms 3.2 / 1.5 / 9.8; 40 ms 1.7 / 0.8 / 5.0; 40 ms at 100 Mbit/s 3.9 / 2.1 / 6.7; 100 ms at 200 Mbit/s
  3.4 / 1.9 / 10.6. With 0.1–1% of packets lost it varies too much to rank.
- **What did it**: batches of datagrams (100 MB took 45,773 `recvfrom`, now 2,260 `recvmsg_x`); fewer acknowledgements; connections that aren't copied to be asked something (`StaysInPlace`: 13 bytes 148 → 93 M
  instructions, and 30% of `-Z`'s profile); waking for a batch rather than a datagram (500 KB × 160: `kevent` 14,089 → 1,207).
- **Rejected**: opening packets straight into the stream's ring, ending slow start early, large batches from the start.

## 2026-12-24: what the options cost each transfer

The whole program, 5,000 requests of 13 bytes to `./servers`' nginx, M instructions (Apple M1 Max, the least of three; about 55 of each number is the launch).

| | before | options shared | and read once | per request, launch left out |
|---|--:|--:|--:|--:|
| HTTP/1.1 | 633 | 583 | **459** | 116 K → 81 K |
| HTTP/2 | 748 | 691 | **575** | 139 K → 104 K |
| HTTP/3 | 771 | 712 | **600** | 143 K → 109 K |
| HTTP/1.1, `-Z` | 689 | 600 | **486** | 127 K → 86 K |
| HTTP/2, `-Z` | 904 | 857 | **535** | 170 K → 96 K |
| HTTP/3, `-Z` | 654 | 569 | **448** | 120 K → 79 K |

- **`TransferOptions` was copied five times a transfer**, some 40 arrays and references in over 1 KB, retained and released each time. `@Shared` keeps its large parts in objects that copies share until one is changed;
  comparing two connections' TLS options is mostly comparing two addresses.
- **An `@Option` is slow to read**: a call through argument-parser's generic code, and here and there a copy of all 3.5 KB of the command line. `Session.Manners` reads what each transfer needs once.
- **`-Z` listed and sorted every stream after each read** of an HTTP/2 connection, to pace those held to a speed. It does so only when some are.
- Now `send` and `recv` take most of the time.

## 2026-12-24: thousands of URLs in a file of options

`-K FILE` with a `url` line, or `url` and `output` lines, for each request of 13 bytes over HTTP/1.1; M instructions, the whole program (Apple M1 Max, the least of three).

| | before | now | curl (brew) |
|---|--:|--:|--:|
| 1,000 URLs | 917 | **185** | 417 |
| 2,000 URLs | 3,192 | **313** | 722 |
| 1,000 URLs, each with `output` | 2,226 | **199** | 562 |
| 2,000 URLs, each with `output` | 8,368 | **338** | 1,011 |
| 2,000 URLs, `-Z` | 3,197 | **332** | 481 |

It was quadratic: for every value of a repeated option argument-parser copies the set of the places of those before it. `Arguments.lists(_:)` keeps URLs, `-o`, and `-T` from the parser. (Other
options that repeat, `-H` and `-d`, still go through it.) About 55 of each number is the launch, higher on this Mac than with the parser's own branch: its stand-in here defines every option each time.

## 2026-12-24: in one process, after the night's work

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4 to 9. `LibraryBenchmarks` against nginx on this Mac: medians, CPU time (user and system, all threads) and wall time in ms for the whole of a
row's requests. For "at a time" rows the better by CPU of a client's two ways (swurl: threads or one loop; libcurl: threads or `curl_multi`), and of AsyncHTTPClient's two transports (it's POSIX's in nearly every row).

| | swurl | libcurl (brew) | URLSession | AsyncHTTPClient |
|---|--:|--:|--:|--:|
| HTTP/1.1 GET 13 B ×1,000 | **9.5, 49.6** | 22.0, 82.2 | 230, 264 | 63.8, 102 |
| HTTP/1.1 GET 2 KB of JSON ×1,000 | **9.6, 50.3** | 24.7, 84.0 | 238, 283 | 66.4, 105 |
| HTTP/1.1 POST 1 KB ×1,000 | **10.4, 27.1** | 21.4, 56.1 | 309, 307 | 73.0, 87.5 |
| HTTP/1.1 GET 13 B, new connections ×100 | **5.4, 15.0** | 7.8, 21.8 | 58.4, 70.7 | 15.3, 23.8 |
| HTTP/1.1 GET 13 B, 16 at a time ×1,600 | **20.9, 26.1** | 25.9, 53.1 | 364, 174 | 144, 32.0 |
| HTTP/1.1 GET 100 MB | **6.8, 13.6** | 7.4, 13.1 | 22.8, 20.9 | 14.8, 18.0 |
| HTTP/1.1 GET 100 MB, chunked | **21.7, 83.2** | 23.7, 73.0 | 110, 101 | 36.5, 80.7 |
| HTTP/1.1 GET 100 MB, gzip | **130, 130** | 183, 184 | 138, 139 | 312, 312 |
| HTTP/1.1 POST 100 MB | **16.9, 17.1** | 22.5, 23.2 | 18.5, 15.4 | 17.1, 17.2 |
| HTTP/1.1, TLS, GET 13 B ×1,000 | **9.9, 48.6** | 26.2, 85.4 | 244, 294 | 65.7, 107 |
| HTTP/1.1, TLS, GET 13 B, new connections ×100 | **25.4, 62.1** | 69.8, 128 | 214, 351 | 66.8, 133 |
| HTTP/1.1, TLS, GET 100 MB | **33.2, 66.3** | 46.4, 68.4 | 74.8, 67.8 | 63.5, 65.0 |
| HTTP/1.1, TLS, POST 100 MB | **20.3, 50.2** | 83.1, 84.2 | 47.7, 64.5 | 30.3, 66.4 |
| HTTP/2 GET 13 B ×1,000 | **11.9, 52.0** | 34.5, 97.6 | 241, 282 | 85.8, 124 |
| HTTP/2 GET 13 B, new connections ×100 | **32.6, 75.0** | 76.3, 141 |  |  |
| HTTP/2 GET 2 KB of JSON ×1,000 | **13.8, 62.1** | 38.0, 111 | 259, 341 | 99.7, 148 |
| HTTP/2 GET 10 KB ×1,000 | **15.3, 61.3** | 37.1, 104 | 253, 303 | 114, 152 |
| HTTP/2 GET 100 KB ×200 | **8.5, 25.9** | 14.3, 36.0 | 59.1, 80.2 | 40.8, 57.3 |
| HTTP/2 GET 500 KB ×100 | **18.5, 39.6** | 26.8, 45.6 | 62.2, 70.1 | 56.0, 60.0 |
| HTTP/2 POST 1 KB ×200 | **5.2, 17.0** | 9.9, 25.1 | 71.8, 78.0 | 24.9, 34.1 |
| HTTP/2 GET 13 B, 16 at a time ×1,600 | **19.8, 36.6** | 32.8, 33.3 | 291, 156 | 137, 56.5 |
| HTTP/2 GET 13 B, 100 at a time ×2,000 | **24.6, 42.9** | 39.5, 39.8 | 343, 195 | 159, 68.3 |
| HTTP/2 GET 2 KB of JSON, 16 at a time ×1,600 | **22.9, 36.9** | 36.1, 36.2 | 312, 159 | 141, 64.4 |
| HTTP/2 GET 2 KB of JSON, 100 at a time ×2,000 | **27.4, 46.0** | 44.3, 44.6 | 392, 207 | 168, 76.5 |
| HTTP/2 GET 10 KB, 16 at a time ×1,600 | **23.4, 38.9** | 38.2, 39.5 | 308, 166 | 147, 69.9 |
| HTTP/2 GET 100 KB, 16 at a time ×320 | **15.7, 31.0** | 25.8, 30.5 | 87.3, 46.1 | 58.9, 38.1 |
| HTTP/2 GET 500 KB, 16 at a time ×160 | **32.2, 60.9** | 43.8, 52.6 | 103, 72.5 | 80.6, 63.5 |
| HTTP/2 GET 13 B under 30 fields ×1,000 | **17.9, 63.0** | 52.4, 119 | 332, 420 | 106, 144 |
| HTTP/2 GET 13 B under 30 fields, 16 at a time ×1,600 | **29.6, 39.5** | 51.2, 52.1 | 429, 249 | 162, 93.1 |
| HTTP/2 POST 1 KB, 16 at a time ×1,600 | **19.6, 35.1** | 47.0, 47.6 | 430, 209 | 177, 102 |
| HTTP/2 POST 100 KB, 16 at a time ×320 | **12.1, 20.1** | 32.1, 33.6 | 110, 61.0 | 46.3, 32.2 |
| HTTP/2 GET 13 B, new connections by the server's doing ×100 | **34.7, 104** | 85.3, 187 | 255, 406 | 84.1, 194 |
| HTTP/2 GET 100 MB | **37.8, 73.4** | 51.5, 71.8 | 96.3, 86.0 | 78.2, 76.3 |
| HTTP/2 POST 20 MB | **4.7, 9.0** | 17.7, 21.3 | 13.4, 15.2 | 5.9, 12.9 |
| HTTP/3 GET 13 B ×1,000 | **26.3, 404** | 76.7, 634 | 445, 1001 |  |
| HTTP/3 GET 13 B, new connections ×100 | **110, 912** | 190, 1079 |  |  |
| HTTP/3 GET 2 KB of JSON ×1,000 | **29.9, 429** | 80.2, 650 | 461, 977 |  |
| HTTP/3 GET 10 KB ×1,000 | **47.7, 737** | 85.2, 715 | 560, 1157 |  |
| HTTP/3 GET 100 KB ×200 | **22.0, 250** | 22.5, 192 | 110, 275 |  |
| HTTP/3 GET 500 KB ×100 | **20.4, 85.8** | 34.1, 173 | 99.9, 219 |  |
| HTTP/3 POST 1 KB ×200 | **8.3, 57.5** | 14.0, 62.1 | 123, 271 |  |
| HTTP/3 GET 13 B, 16 at a time ×1,600 | **7.7, 66.7** | 53.5, 225 | 454, 255 |  |
| HTTP/3 GET 13 B, 100 at a time ×2,000 | **9.7, 48.1** | 160, 505 | 545, 526 |  |
| HTTP/3 GET 2 KB of JSON, 16 at a time ×1,600 | **12.0, 105** | 37.9, 370 | 485, 393 |  |
| HTTP/3 GET 2 KB of JSON, 100 at a time ×2,000 | **13.9, 51.6** | 53.2, 122 | 555, 458 |  |
| HTTP/3 GET 10 KB, 16 at a time ×1,600 | **19.9, 108** | 38.7, 604 | 512, 551 |  |
| HTTP/3 GET 10 KB, 100 at a time ×2,000 | **19.1, 66.1** | 110, 442 | 571, 649 |  |
| HTTP/3 GET 100 KB, 16 at a time ×320 | **14.1, 66.0** | 21.7, 95.1 | 127, 157 |  |
| HTTP/3 GET 500 KB, 16 at a time ×160 | **27.3, 83.5** | 46.1, 71.1 | 143, 270 |  |
| HTTP/3 POST 1 KB, 16 at a time ×1,600 | **30.9, 660** | 72.2, 747 | 638, 360 |  |
| HTTP/3 POST 100 KB, 16 at a time ×320 | **34.6, 774** | 128, 4106 | 170, 855 |  |
| HTTP/3 GET 100 MB | **33.3, 169** | 58.7, 354 | 95.9, 192 |  |
| HTTP/3 POST 20 MB | **10.9, 507** | 80.2, 3968 | 21.8, 502 |  |

**CPU**: swurl's is the least in every row; a tie for 100 MB up over HTTP/1.1, where nothing is encrypted, and for 100 KB over HTTP/3 in this run (0.98; 0.26 to 0.78 in three others). **Wall time**: the least or level
where swurl isn't waiting for nginx. HTTP/3 rows of short requests vary by a factor of two in every client from run to run: what they measure on loopback is how soon macOS wakes the other process, five or six times for
100 KB. (Checked with a trace of every packet: no window is ever full, and neither waiting for bursts nor not waiting changes it.) Small HTTP/3 uploads take 0.44 ms each at any width, for curl too: one connection's worth of
nginx's proxying; URLSession opens two.

As whole programs, in turn with curl, two of the rows behind are ahead (medians, wall time in ms): 100 MB in chunks 88 to 95; 500 KB 16 at a time over HTTP/3, 160 of them, 338 to 415, and 592 to 1278 for 600.

## 2026-12-24: whole programs over many cases

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, other work running (load 7 to 20). `swurl` and brew's curl 8.24.0 in turn against nginx on this Mac (four workers), medians of 5 runs (TLS uploads: 9), ms with the
program's launch. "CPU" is user and system time as `time -p` tells it, to 10 ms.

| | wall: swurl | curl | CPU: swurl | curl |
|---|---:|---:|---:|---:|
| **HTTP/1.1**, 100 MB | 30 | 30 | 10 | 20 |
| 4 × 100 MB, `-Z` | 80 | 90 | 40 | 60 |
| 2,000 × 13 bytes | 120 | 270 | 20 | 120 |
| the same, `-Z` | 40 | 110 | 40 | 80 |
| 200 × 500 KB, `-Z` | 30 | 40 | 20 | 30 |
| 100 MB up | 40 | 60 | 10 | 30 |
| **HTTP/1.1, TLS**, 100 MB | 90 | 100 | 50 | 80 |
| 4 × 100 MB, `-Z` (least) | 295 (114) | 259 (178) | 170 (100) | 210 (160) |
| 2,000 × 13 bytes | 120 | 290 | 20 | 130 |
| the same, `-Z` | 40 | 160 | 50 | 110 |
| 200 × 500 KB, `-Z` | 50 | 100 | 50 | 80 |
| 100 MB up | 78 | 114 | 30 | 100 |
| 20 × 10 MB up, `-Z` | 138 | 210 | 70 | 190 |
| **HTTP/2**, 100 MB | 90 | 100 | 50 | 70 |
| 4 × 100 MB, `-Z` | 340 | 340 | 190 | 260 |
| 2,000 × 13 bytes | 130 | 310 | 30 | 150 |
| the same, `-Z` | 60 | 80 | 30 | 70 |
| 200 × 500 KB, `-Z` | 110 | 110 | 60 | 100 |
| 100 MB up | 161 | 180 | 50 | 110 |
| 20 × 10 MB up, `-Z` | 156 | 244 | 90 | 230 |
| **HTTP/3**, 100 MB | 270 | 290 | 80 | 170 |
| 4 × 100 MB, `-Z` | 540 | 620 | 180 | 350 |
| 2,000 × 13 bytes | 990 | 1,990 | 70 | 330 |
| the same, `-Z` | 60 | 230 | 10 | 90 |
| 200 × 500 KB, `-Z` | 350 | 350 | 80 | 210 |
| 100 MB up | 980 | 6,110 | 70 | 880 |
| 20 × 10 MB up, `-Z` | 1,950 | 13,420 | 350 | 1,610 |
| **`--compressed`**, 100 MB of text over HTTP/1.1, gzip | 140 | 207 | 130 | 190 |
| the same, Brotli | 27 | 82 | 10 | 70 |
| the same, Zstandard | 40 | 53 | 30 | 40 |

The one wall time that's behind is the server's doing: nginx's workers share new connections by chance, and ours, opened within 0.2 ms, end up with one worker more often. Where the times are the same, nginx is what's waited for.

## 2026-12-24: HTTP/3 over a network with delay and loss

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, other work running. nginx on this Mac behind a relay of datagrams that adds delay (each way), a bottleneck with a queue, and random loss,
with the same seeds for both programs; brew's curl 8.24.0 (ngtcp2). Medians of 3 to 11 whole transfers, ms.

| Path: delay each way, Mbit/s, queue, loss | Transfer | curl | swurl |
|---|---|---:|---:|
| 20 ms, 100, 50 ms, 0 | 13 bytes | 95 | 93 |
| | 500 KB down | 356 | 337 |
| | 40 MB down | 3,695 | 3,676 |
| | 100 × 10 KB, `-Z` | 441 | 423 |
| | 5 MB up | 2,256 | **876** |
| the same, 3 ms of jitter | 5 MB up | 2,355 | **830** |
| 20 ms, 20, 100 ms, 0 | 5 MB up | 2,743 | **2,333** |
| 10 ms, 500, 20 ms, 0 | 20 MB up | 3,124 | **2,176** |
| 50 ms, 500, 50 ms, 0 | 40 MB down | 5,193 | 4,933 |
| | 20 MB up | 12,402 | **3,669** |
| 50 ms, 50, 100 ms, 0.1% | 5 MB up | 6,969 | **1,852** |
| 20 ms, 100, 50 ms, 0.5% | 5 MB up | 8,187 (7,012–10,126) | 9,272 (6,282–12,088) |
| 5 ms, unlimited, 1% | 5 MB up | 4,733 | 4,408 |
| 20 ms, 100, 50 ms, 1% | 500 KB down | 2,394 (394–2,647) | 2,123 (397–2,704) |
| | 100 × 10 KB, `-Z` | 3,402 | 2,626 |

Downloads go by the server's congestion control. Uploads go by ours: HyStart++ leaves slow start late enough, and pacing keeps the queue from overflowing. With much random loss both are CUBIC and as slow as
CUBIC is; only another algorithm (BBR) would change that.

From Caddy (quic-go), whose congestion control fills a long path where nginx's doesn't, the size of our receive window counts too. While a lost packet is sent again nothing after it can be read, so what
arrives in that round trip and in the next waits in the window. With 8 MB for a stream the server stood still for a whole round trip after its first loss; it's 24 MB now (48 for the connection), taken only
as it's needed. 40 MB down, medians of 3 to 8, ms:

| Path: delay each way, Mbit/s, queue, loss | curl | swurl, 8 MB | swurl, 24 MB |
|---|---:|---:|---:|
| 50 ms, 500, 50 ms, 0 | 1,689 | 1,772 | **1,613** |
| 100 ms, 200, 50 ms, 0 | 3,598 | 4,150 | **3,424** |
| 20 ms, 1,000, 20 ms, 0 | 764 | 731 | |
| 20 ms, 100, 50 ms, 0 | 3,600 | 3,550 | |
| 20 ms, 100, 50 ms, 0.02% | 6,564 (4,047–14,539) | | 4,663 (3,872–7,155) |

Two other ideas changed nothing that could be measured, and were taken out again: 256 acknowledged ranges instead of 32, and acknowledging a quiet moment's packets after a sixteenth of a round trip
instead of a quarter.

## 2026-12-24: through a proxy that speaks HTTP/2

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, other work running: one run each, brew's curl 8.24.0, a proxy in Node (nghttp2). User and system time, but for the last row.

| Through `--proxy-http2` | curl | swurl |
|---|---:|---:|
| 1 GB down, HTTP/2 within | 1.02 s | 0.75 s |
| peak memory of that | 15.5 MB | 3.6 MB |
| 100 MB up, HTTP/1.1 within | 0.20 s | 0.12 s |
| 1,000 small requests, instructions | 745 M | 245 M |

Transfers without such a proxy cost what they did: within 0.6% in instructions (small requests, HTTP/1.1 and 2; 100 MB over TLS; `-Z`).

## 2026-12-24: revocation lists

Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load up to 48 (trust the instructions and memory). One request with `--crlfile` and a list of a million revoked certificates, against brew's curl:

| | curl | swurl |
|---|---:|---:|
| 47 MB list | 0.54 s, 7,335 M instructions, 417 MB | 0.06 s, 562 M, 90 MB |
| 66 MB list, with reasons | 2.25 s, 15,083 M, 670 MB | 0.08 s, 737 M, 123 MB |
| a small list | 120.6 M instructions | 60.4 M |
| `--cert-status` | 119.9 M | 60.5 M |

Of the 47 MB: decoding PEM 16.8 ms, the signature 15.0 ms, a look-up 9.7 ms. The signature is checked again for each new connection. Without the options nothing changed (an HTTPS request 59.1 → 59.0 M).

## 2026-12-24: resumed TLS sessions and early data

M instructions for each new connection with a request of 13 bytes, the whole program, against nginx: a full handshake (`--no-sessionid`), a resumed session, a resumed one with `--tls-earlydata`.

| | swurl | curl (brew) | URLSession |
|---|--:|--:|--:|
| HTTP/1.1 | 2.2, **1.2**, 1.5 | 7.0, 5.8, 6.2 | 14.2, never resumed |
| HTTP/2 | 2.3, **1.3**, 1.6 | 7.2, 5.9, 6.5 | 15.0, never resumed |
| HTTP/3 | 3.2, **2.7** | 9.6, 8.0 | |

Early data costs instructions and saves a round trip. nginx resumed only every other HTTP/3 connection, for both programs, so that row is half full handshakes.

The same day, with TLS 1.2 resumed, early data over HTTP/3, and early data with `-Z` (least of 7 alternated rounds, load 4 to 6, `mise`'s release build; M instructions and ms of CPU for each new connection):

| | swurl before | swurl | curl (brew) |
|---|--:|--:|--:|
| TLS 1.2, full | 1.34, 0.15 | 1.35, 0.15 | 5.76, 0.70 |
| TLS 1.2, a ticket | 1.35, 0.15 | **0.53, 0.10** | 5.75, 0.65 |
| TLS 1.2, a session ID | 1.35, 0.15 | **0.53, 0.10** | 4.20, 0.55 |
| HTTP/3, full | 1.70, 0.45 | 1.71, 0.45 | 6.55, 1.21 |
| HTTP/3, resumed | 1.22, 0.40 | 1.23, 0.40 | 5.85, 1.11 |
| HTTP/3, early | not early | 1.41, 0.40 | 6.29, 1.16 |
| HTTP/1.1, early, `-Z` | not early | 1.28 | 5.28 |
| HTTP/3, early, `-Z` | not early | 1.66 | 5.98 |

And what it's for, over a relay that adds 20 ms to a round trip, the median time of a request in ms:

| | swurl before | swurl | curl (brew) |
|---|--:|--:|--:|
| HTTP/3, early | 58 | **32** | 27 |
| HTTP/1.1, early, `-Z` | 60 | **31** | 27 |
| HTTP/3, early, `-Z` | 62 | **31** | 31 |
| TLS 1.2, resumed | 88 | **60** | 89 |

curl resumed nothing with that TLS 1.2 server's tickets. About one request in three isn't early, for curl too: nginx gives two tickets for a full handshake, and each is used once.

## 2026-12-24: many HTTP/2 transfers at once

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4. `LibraryBenchmarks` against `./servers`' nginx, each library in turn, while other work ran: judge by instructions; CPU
times are the least of the rounds. `-Z` was a thread for each transfer; it's one loop now (`ARCHITECTURE.md`, "one kqueue"). HTTP/2 over TLS; CPU time in ms, M instructions. (The loop and libcurl use one
connection. The threads had one each, and only about as many ran at once as there are cores, whatever the width.)

| | swurl's loop | swurl's threads | libcurl (brew, multi) | AsyncHTTPClient (POSIX) |
|---|--:|--:|--:|--:|
| 1,600 × 13 bytes, 16 at once | **13.7, 92** | 25.2, 148 | 40.8, 275 | 102, 709 |
| 2,000 × 13 bytes, 100 at once | **14.0, 112** | 36.8, 185 | 51.9, 360 | 133, 834 |
| 1,600 × 2 KB, 16 at once | **22.3, 132** | 25.9, 172 | 40.1, 336 | 134, 812 |
| 2,000 × 2 KB, 100 at once | **24.2, 152** | 33.4, 213 | 47.9, 374 | 137, 984 |
| 1,600 × 10 KB, 16 at once | **23.3, 149** | 26.2, 187 | 40.0, 345 | 114, 860 |
| 320 × 100 KB, 16 at once | **18.2, 137** | 18.3, 154 | 24.4, 223 | 54.8, 415 |
| 160 × 500 KB, 16 at once | **37.8, 310** | 40.6, 311 | 51.9, 468 | 77.0, 705 |
| 1,600 × 13 bytes with 30 fields | **33.6, 222** | 33.8, 251 | 51.0, 506 | 280, 1,212 |
| 1,600 × 1 KB up | **17.3, 115** | 49.7, 265 | 33.5, 246 | 219, 1,032 |
| 320 × 100 KB up | **10.3, 130** | 17.5, 172 | 26.8, 256 | 39.6, 326 |

- **Wall time went the other way for large bodies**: 160 × 500 KB took 58 ms, the threads 39. (One thread opens every record now.)
- **The whole program** against brew's curl with `-Z`, M instructions: 1,000 × 2 KB, 206 (curl 511); 1,000 × 13 bytes, 100 at once, 206 (471); 200 × 500 KB, 523 (793); HTTP/1.1 over
  ten connections, 220 (544).
- **What it cost the rest**: 0.55 M instructions at launch, and 8 K for each request on a kept connection.
- **Rejected**: `@exclusivity(unchecked)` on the transfers' state: the checks were about 8% of samples, but under strict memory safety every access would become `unsafe`.

## 2026-12-23: encrypted uploads past AsyncHTTPClient's

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4. `LibraryBenchmarks`. (Corrected the same night: the AsyncHTTPClient column was labelled POSIX, but was its default client, on
Network.framework. Its client on NIO's own sockets, the faster one, is the second table.)

The program before this section's changes, the one after, and AsyncHTTPClient's **default client** (Network.framework), in turn, two rounds, load 3–4. Medians: CPU time, wall time, in ms.

| | swurl before | swurl now | AsyncHTTPClient, default |
|---|--:|--:|--:|
| HTTP/2, 20 MB up | 7.3, 11.3 | **4.7**, 10.3 | 11.2, 15.0 |
| TLS, 100 MB up | 38.5, 72.1 | **25.9**, 69.8 | 45.7, 77.8 |
| TLS, 100 MB down | 52.5, 88.7 | **46.9**, 90.6 | 298, 237 |
| HTTP/2, 100 MB down | 50.2, 83.7 | **44.1**, 82.8 | 400, 338 |
| HTTP/1.1, 100 MB up | 18.6, 20.1 | 19.3, 20.8 | 22.4, 23.0 |
| HTTP/1.1, 100 MB down | 8.6, 19.6 | 8.9, 19.9 | 230, 206 |
| HTTP/3, 20 MB up | 16.3, 37.7 | 15.0, 37.4 | – |
| HTTP/3, 100 MB down | 62.6, 120 | 59.0, 118 | – |
| 1,000 × 13 bytes, HTTP/1.1 | 9.6, 49.5 | 9.6, 49.6 | 113, 131 |
| 1,000 × 13 bytes, TLS | 11.1, 51.0 | 11.2, 51.3 | 121, 142 |
| 1,000 × 13 bytes, HTTP/2 | 14.4, 55.8 | 13.9, 55.2 | 152, 165 |
| 1,000 × 1 KB up, HTTP/1.1 | 11.5, 30.3 | 11.5, 30.2 | 131, 116 |

Against **AsyncHTTPClient (POSIX)**, in turn, while other work ran (load 4 and up, so wall times are rough), five rounds for the first four rows, two for the rest. Least and median CPU time; least and
median wall time, in ms.

| | swurl, CPU | NIO, CPU | swurl, wall | NIO, wall |
|---|--:|--:|--:|--:|
| HTTP/2, 20 MB up | **3.7, 4.6** | 5.6, 6.3 | 9.3, 10.6 | 12.8, 14.2 |
| TLS, 100 MB up | **20.9, 24.9** | 29.9, 32.8 | 51.6, 66.9 | 65.9, 84.3 |
| TLS, 100 MB down | **40.6, 50.8** | 78.8, 101 | 76.6, 96.9 | 84.3, 94.5 |
| HTTP/2, 100 MB down | **48.4, 54.9** | 92.2, 105 | 82.1, 103 | 80.5, 93.3 |
| HTTP/1.1, 100 MB up | 18.3, 20.3 | **16.6, 19.9** | 18.6, 23.7 | 18.6, 22.6 |
| HTTP/1.1, 100 MB down | **8.1, 11.9** | 18.7, 20.7 | 15.7, 24.3 | 20.1, 23.4 |
| 1,000 × 13 bytes, HTTP/1.1 | **10.8, 12.2** | 67.2, 72.9 | 44.1, 55.3 | 95.7, 112 |
| 1,000 × 13 bytes, TLS | **11.7, 18.5** | 73.5, 85.7 | 51.3, 81.8 | 114, 122 |
| 1,000 × 13 bytes, HTTP/2 | **14.5, 16.2** | 100, 103 | 50.7, 61.8 | 136, 141 |
| 1,000 × 1 KB up, HTTP/1.1 | **9.5, 10.6** | 66.2, 76.0 | 21.3, 27.6 | 62.2, 89.4 |

Before these changes swurl took more CPU time than NIO for both encrypted uploads (least of the same five rounds, the old program in turn with the others: 6.8 ms to 5.6 over HTTP/2, 32.6 to 29.9 over TLS). An HTTP/1.1 upload without TLS is a tie, all of it the kernel's; a large
download's wall time is a tie too, set by nginx.

- **AES-GCM** is most of it (`../CryptoComparison/RESULTS.md`, "2026-12-23: AES-GCM past the assembly"): a 16 KB record takes 0.7 of the time of BoringSSL's assembly, which NIO uses. Wall
  time hardly moves over TLS: swurl works for less than half of it, and the rest is probably nginx, whose time wasn't measured.
- **Batches grow**, 128 KB to 512 KB, while the socket takes them whole: 4.9 ms → 4.7 for 20 MB over HTTP/2, no more at 1 MB, and nothing certain at 100 MB over TLS. With the old AES-GCM
  the same change looked larger (7.7 → 7.0).
- **64 KB of ciphertext a read**, not 32: 4–8% less CPU time for large downloads; 128 to 512 KB no less.
- **A file is read into the buffer it's sent from**, 128 KB at a time, not 64 KB into an array and then copied: a 100 MB file over TLS takes 120 M cycles, not 166 M (AES-GCM's part included), 398 M instructions, not 455.
- To a server that reads 30 MB slowly the body arrives whole, with a peak memory of 2.9 MB, 2.8 before.
- **What's left is the kernel's**: `sendto` is 40% of an HTTP/2 upload, `recvfrom` 53% of a download. `SO_SNDBUF` is left alone, since setting it turns the kernel's own tuning off.

## 2026-12-23: the internet, uploads, and QUIC against TCP (another Mac)

**Apple M1 Max (8P+2E, 64 GB)**, macOS 27.3.1 (26C91), Swift 6.4.4, load 3–8: not the M3 Ultra of the sections below, whose times aren't comparable with these. argument-parser is
a stand-in here (the fork's branch wasn't on this Mac; its `@DirectParsing` does nothing), so what launching costs isn't either.

**Gates**: every threshold (swurl, HTTPBytes, Bytes' CryptoBenchmarks) and codegen gate (HTTPBytes, Bytes) set on the M3 Ultra passes on this Mac as it is, before these changes and after.

**Uploads from memory**, in one process (`LibraryBenchmarks`, medians), old and new sources built side by side and run in turn, twice each: total CPU time and wall time in ms, instructions.

| | swurl before | swurl now | AsyncHTTPClient (POSIX) | URLSession |
|---|--:|--:|--:|--:|
| HTTP/2, 20 MB | 8.7, 13, 92 M | **7.0**, 11, 81 M | 5.7, 13, 65 M | 13–14, 15–17, 147 M |
| HTTP/3, 20 MB | 15–16, 34–35, 133 M | **15**, 32–34, 128 M | – | 18–20, 35–37, 185 M |
| TLS, HTTP/1.1, 100 MB | 39–58, 58–65, 349–417 M | **35–37**, 57, 334–340 M | 32, 68–72, 328 M | 47, 68–76, 497 M |
| HTTP/1.1, 100 MB | 17, 17–18, 108 M | 17, 18, 107 M | 18, 18, 107 M | 21–22, 19–20, 124 M |

- HTTP/2 seals the caller's bytes where they are, and uploads seal 128 KB for each `send` instead of 64. About half of HTTP/2's gain is each one's. 256 KB was hardly better.
- What NIO still had over it in HTTP/2 (1.2 ms of CPU time here) was larger writes (about 575 KB with each `write` that succeeds, 129 KB with each of swurl's `sendto`s) and BoringSSL's
  AES-GCM. Both are dealt with in the section above. The frames' 9-byte headers weren't it: NIO seals each as a record of its own too.
- HTTP/3 saves a copy, which its time doesn't show: it's in sealing and in one `send` for each datagram.
- **HTTP/1.1 without TLS is the kernel's time**: a loop in C, 90 combinations of what's sent at once (128 KB to all of it), `SO_SNDBUF` (unset to 4 MB), `SO_SNDLOWAT`, and blocking or not, had
  medians of 17–24 ms. The M3 Ultra's 16 ms to URLSession's 13 isn't seen on this Mac.
- Small requests take 0.3–0.8 M instructions more than before of 60–64 M, plain HTTP/1.1 too: the program is 33 KB larger.

**`--http3` where UDP goes unanswered**, time to connect, three runs each:

| | before | now | brew's curl |
|---|--:|--:|--:|
| github.com | 0.34–0.37 s | 0.14 s | 0.14 s |
| nginx.org | 0.32–0.55 s | 0.22–0.23 s | 0.22–0.23 s |
| www.cloudflare.com (answers: HTTP/3) | 0.02–0.07 s | 0.02 s | 0.02 s |

A host that refuses TCP and drops UDP now takes 3 s to fail, not 0.3: QUIC gets the time for its first packet to be repeated.

**On the internet** (`mise run internet`): 45 requests to eleven sites and badssl.com, by HTTP/1.1, 2, and 3, have the exit code, version, and status of brew's curl 8.24.0, and 28 MB the same
bytes by each. 60 KB uploaded over HTTP/2 came back whole from three echo servers. Over HTTP/3 only nghttp2.org took an upload, and answered 502 (curl's too). Refused where macOS's curl
isn't: example.com, whose root isn't in `/etc/ssl/cert.pem`. (Since 2026-12-24 macOS is asked too when no roots are named: that site and intel.com, europa.eu, and visa.com answer, and `internet` asks the last three.)

Open from there: badssl.com's rsa8192 ends with 35 where curl says 60, and its incomplete-chain gave both programs different answers from run to run.

**Whole programs** (`./compare --rounds 5`), wall and CPU time in seconds, instructions:

| | swurl | brew's curl |
|---|--:|--:|
| 1 GB uploaded | **0.17**, 0.16, 1.39 G | 0.31, 0.30, 2.24 G |
| 1 GB uploaded, TLS | **0.55**, 0.44, 3.97 G | 0.95, 0.94, 6.74 G |
| 20 MB uploaded, HTTP/2 | **0.02**, 0.00, 151 M | 0.03, 0.02, 285 M |
| 20 MB uploaded, HTTP/3 | **0.04**, 0.02, 201 M | 0.08, 0.06, 607 M |
| 1 GB to `/dev/null` | **0.17**, 0.07, 439 M | 0.18, 0.12, 875 M |
| 1 GB to `/dev/null`, TLS | 0.70, 0.43, 4.43 G | **0.69**, 0.52, 5.16 G |
| 1 GB to `/dev/null`, HTTP/2 | 0.73, 0.44, 4.61 G | **0.69**, 0.55, 5.59 G |
| 1 GB to `/dev/null`, HTTP/3 | **1.28**, 0.67, 6.29 G | 1.32, 0.80, 7.39 G |

## 2026-12-23: whole programs against curl, wget, xh, and nscurl

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2–4. swurl by `mise run build`; macOS's curl and brew's (8.24.0, OpenSSL, ngtcp2);
wget 1.25.0; xh 0.26.3 (Rust's reqwest, rustls); nscurl, macOS's own, on URLSession. `./compare --rounds 5` against nginx on the loopback interface, the programs
taking turns; uploads go to a small server that reads them whole and answers with their size. Each figure is the least of 5 rounds (25 for 13 bytes).
`./compare --check` ran every command first: what it wrote compared with the file, its upload's size as the server counted it, and the protocol the server saw.

Wall time and CPU time, in seconds:

| | swurl | macOS's curl | brew's curl | wget | xh | nscurl |
|---|--:|--:|--:|--:|--:|--:|
| **HTTP/1.1** | | | | | | |
| 1 GB to a file | **0.17**, 0.14 | 0.32, 0.28 | 0.30, 0.28 | 0.19, 0.17 | **0.17**, 0.21 | 0.20, 0.33 |
| 1 GB to `/dev/null` | **0.15**, 0.07 | 0.17, 0.12 | 0.17, 0.12 | 0.16, 0.09 | 0.17, 0.17 | 0.18, 0.26 |
| 1 GB into a pipe | 0.19, 0.12 | 0.21, 0.16 | 0.22, 0.16 | **0.16**, 0.13 | 0.19, 0.20 | 0.22, 0.15 |
| 100 MB in small chunks | **0.07**, 0.03 | **0.07**, 0.04 | **0.07**, 0.04 | **0.07**, 0.03 | **0.07**, 0.05 | 0.08, 0.12 |
| 100 MB of gzip, decoded | **0.12**, 0.11 | 0.19, 0.18 | 0.19, 0.18 | **0.12**, 0.11 | 0.32, 0.32 | 0.13, 0.12 |
| 1 GB uploaded | 0.16, 0.15 | 0.52, 0.33 | 0.28, 0.28 | 0.56, 0.55 | 1.22, 1.66 | **0.15**, 0.19 |
| 20 MB as a POST | **0.00**, 0.00 | 0.02, 0.01 | 0.02, 0.01 | 0.02, 0.01 | 0.03, 0.02 | 0.02, 0.01 |
| **TLS 1.3** | | | | | | |
| 1 GB to `/dev/null` | **0.61**, 0.43 | 2.34, 2.33 | 0.64, 0.53 | 0.64, 0.57 | 0.66, 0.71 | 0.68, 0.86 |
| 1 GB to a file | **0.57**, 0.55 | 2.69, 2.68 | 0.64, 0.62 | **0.57**, 0.55 | 0.61, 0.77 | 0.62, 0.87 |
| 1 GB uploaded | **0.48**, 0.39 | 3.52, 3.32 | 0.68, 0.66 | 0.87, 0.86 | 1.25, 1.75 | 0.51, 0.38 |
| **HTTP/2** | | | | | | |
| 1 GB to `/dev/null` | **0.65**, 0.46 | 2.42, 2.41 | 0.69, 0.58 | – | 0.70, 1.01 | 0.70, 0.84 |
| 1 GB to a file | **0.60**, 0.58 | 2.89, 2.86 | 0.85, 0.83 | – | 0.73, 1.19 | 0.68, 0.89 |
| 20 MB uploaded | **0.02**, 0.00 | 0.08, 0.06 | 0.03, 0.02 | – | 0.05, 0.05 | 0.03, 0.02 |
| **HTTP/3** | | | | | | |
| 1 GB to `/dev/null` | **1.15**, 0.77 | – | 1.21, 0.85 | – | – | 1.23, 1.56 |
| 1 GB to a file | **1.15**, 0.94 | – | 1.24, 1.07 | – | – | 1.20, 1.72 |
| 20 MB uploaded | **0.04**, 0.01 | – | 0.08, 0.05 | – | – | 0.05, 0.02 |

Instructions:

| | swurl | macOS's curl | brew's curl | wget | xh | nscurl |
|---|--:|--:|--:|--:|--:|--:|
| **HTTP/1.1** | | | | | | |
| GET, 13 bytes | **54.4 M** | 56.4 M | 119 M | 92.2 M | 70.2 M | 126 M |
| 100 GETs, one connection | **71 M** | 96.6 M | 155 M | 118 M | – | – |
| 1 GB to a file | **1.07 G** | 3.03 G | 3.11 G | 1.51 G | 1.66 G | 2.12 G |
| 1 GB to `/dev/null` | **468 M** | 912 M | 927 M | 681 M | 1.04 G | 1.79 G |
| 1 GB into a pipe | **747 M** | 1.08 G | 1.15 G | 857 M | 1.2 G | 902 M |
| 100 MB in small chunks | **260 M** | 309 M | 361 M | 348 M | 375 M | 901 M |
| 100 MB of gzip, decoded | **1.04 G** | 1.87 G | 1.93 G | 1.39 G | 3.09 G | 1.4 G |
| 1 GB uploaded | 1.43 G | 2.46 G | 2.22 G | 4.41 G | 8.26 G | **1.32 G** |
| 20 MB as a POST | **75.9 M** | 163 M | 218 M | 168 M | 226 M | 157 M |
| **TLS 1.3** | | | | | | |
| GET, 13 bytes | **57.6 M** | 64.4 M | 131 M | 181 M | 440 M | 147 M |
| 100 GETs, one connection | **74.9 M** | 108 M | 168 M | 208 M | – | – |
| 1 GB to `/dev/null` | **4.68 G** | 26.4 G | 5.64 G | 6.35 G | 6.92 G | 8.53 G |
| 1 GB to a file | **6.45 G** | 30 G | 8.34 G | 7.43 G | 8.14 G | 9.42 G |
| 1 GB uploaded | **4.16 G** | 28.7 G | 6.68 G | 8.25 G | 11.1 G | 5 G |
| **HTTP/2** | | | | | | |
| GET, 13 bytes | **57.9 M** | 64.7 M | 132 M | – | 440 M | 147 M |
| 100 GETs, one connection | **77.1 M** | 114 M | 175 M | – | – | – |
| 1 GB to `/dev/null` | **4.93 G** | 27.3 G | 6.13 G | – | 9.33 G | 8.96 G |
| 1 GB to a file | **6.82 G** | 32.7 G | 10.8 G | – | 12.5 G | 10.3 G |
| 20 MB uploaded | **151 M** | 651 M | 288 M | – | 690 M | 299 M |
| **HTTP/3** | | | | | | |
| GET, 13 bytes | **58.9 M** | – | 135 M | – | – | 187 M |
| 100 GETs, one connection | **84 M** | – | 176 M | – | – | – |
| 1 GB to `/dev/null` | **7.25 G** | – | 8.6 G | – | – | 14.2 G |
| 1 GB to a file | **9.29 G** | – | 13 G | – | – | 16.4 G |
| 20 MB uploaded | **205 M** | – | 613 M | – | – | 374 M |

Peak memory: swurl 2.3–4.4 MiB; the curls 2.9–4.7, and 44 with `--data-binary`, which they read whole; wget 2.6–5.0; xh 3.9–7.9, and 108 with gzip; nscurl 4.8–39,
and 73 with gzip.

- **A dash is what a tool can't do**: wget has HTTP/1.1 only, brew's xh is built without HTTP/3, as macOS's curl is, and xh and nscurl take one URL.
- **Where swurl isn't first**: wget is faster into a pipe (0.16 s to 0.19, though with 15% more instructions), and level with it to a file with TLS and with gzip. nscurl uploads
  without TLS as fast, with 8% fewer instructions. xh is level to a file.
- **nscurl does less with TLS**: it can't be given a root certificate, so it runs with `-k` and leaves the server's unchecked. All the others check it. (Its exit code
  says little: it's 0 for a command line it refuses.)
- **xh saves with `-d`** here. With `-o` alone it holds the whole body in memory (1.0 GiB for 1 GB), which compressed bodies still need. Its small requests with TLS cost 440 M
  instructions, 380 M more than swurl's.
- **The 13-byte rows include about 12 M instructions of the shell that starts each program** ("Launching", below): without it swurl takes 42 M, macOS's curl 44 M.
- **`chunked` has no single number**: swurl took 157 M to 260 M in different runs, by how many reads the timing cut the transfer into.
- **1 GB to nowhere takes as long as nginx does**: every client waits for it.
- **HTTP/3 uploads** gain from larger datagrams here: on the loopback interface swurl allows itself 9,216 bytes, which ngtcp2 doesn't. With 1,452, as on a real network, both send 15,080
  datagrams for 20 MB, and swurl takes 0.06–0.07 s of system time to curl's 0.04 s: its `send` calls cost more, spread out where ngtcp2's come in bursts.
- **macOS's curl is slow with TLS** because its LibreSSL is; brew's, on OpenSSL, is the one to beat.
- **Two rows of the table before this one were wrong.** "1 GB through a pipe" went to a file (`Tools/compare-runs` keeps a program's output in one); it's a pipe now. And uploads
  went to an nginx that answered without reading them: curl and swurl sent everything all the same, but with the server that reads it all macOS's curl takes 0.52 s, not 0.27 s.

## 2026-12-23: in one process, against libcurl, URLSession, and AsyncHTTPClient

The same machine, load 3–4. `mise run libraries` (`Benchmarks/Benchmarks/LibraryBenchmarks`, baselines `libraries-1`, `libraries-2`, and `libraries-mallocs`): the same servers, so the server's
work isn't in these figures. libcurl is macOS's (LibreSSL) and brew's 8.24.0 (OpenSSL); AsyncHTTPClient is 1.37.1, as it comes on macOS (Network.framework) and on NIO's own sockets
with BoringSSL, as on Linux. Everyone checks the certificate, and before each benchmark the protocol and the size of what came are checked. Large bodies are counted as
they arrive, never gathered: for URLSession that takes a delegate.

Milliseconds, the medians of two runs, the lowest in bold; ×1000 makes a row's milliseconds microseconds a request:

| | swurl | libcurl (macOS) | libcurl (brew) | URLSession | AsyncHTTPClient | … on NIO's sockets |
|---|--:|--:|--:|--:|--:|--:|
| **HTTP/1.1** | | | | | | |
| GET 13 B ×1000 | **38** | 81 | 68–69 | 199–208 | 89–90 | 74 |
| GET 2 KB of JSON ×1000 | **41–42** | 84–85 | 72 | 208–212 | 93–94 | 80 |
| POST 1 KB ×1000 | **23** | 62 | 53–54 | 232–235 | 82 | 61–62 |
| GET 13 B, 16 at a time ×1600 | **31** | 32–35 | 32–33 | 141–147 | 43 | 34 |
| GET 100 MB | 14–15 | **13–14** | **13–18** | 14–17 | 172–173 | 14–17 |
| GET 100 MB, chunked | 79–80 | **77–78** | 80 | 81–82 | 179 | 79–82 |
| GET 100 MB, gzip | 100–103 | 139–145 | 139 | **98–99** | 391–392 | 255–267 |
| POST 100 MB | 16 | 44–45 | 22–24 | **13** | 18 | 15 |
| GET 13 B, new connections ×100 | **11** | 14 | 13 | 50 | 31–32 | 17–18 |
| **TLS 1.3** | | | | | | |
| GET 13 B ×1000 | **40–41** | 87 | 68 | 207–215 | 102–103 | 75–76 |
| GET 100 MB | **60–61** | 228–230 | 62 | 64–67 | 177–178 | **60** |
| POST 100 MB | **46–49** | 334–338 | 60 | 47–48 | 49–52 | 59–60 |
| GET 13 B, new connections ×100 | **45–47** | 78–79 | 83–89 | 250–268 | 199–228 | 88–91 |
| **HTTP/2** | | | | | | |
| GET 13 B ×1000 | **43** | 102–105 | 82–84 | 215–228 | 117 | 91 |
| GET 13 B, 16 at a time ×1600 | **30–33** | 45–50 | 33–35 | 113–115 | 50 | 44–45 |
| GET 100 MB | 64 | 226–234 | 65–66 | 68–70 | 262–265 | **63–64** |
| POST 20 MB | 12 | 71–72 | 18 | 14 | **11–12** | **11–12** |
| **HTTP/3** | | | | | | |
| GET 13 B ×1000 | **49** | – | 84–85 | 239–257 | – | – |
| GET 100 MB | **94** | – | 98–99 | 97–100 | – | – |
| POST 20 MB | 33 | – | 64–65 | **30** | – | – |

CPU time in milliseconds, of all the process's threads, and mallocs:

| | swurl | libcurl (macOS) | libcurl (brew) | URLSession | AsyncHTTPClient | … on NIO's sockets |
|---|--:|--:|--:|--:|--:|--:|
| **HTTP/1.1** | | | | | | |
| GET 13 B ×1000 | 8.4 · 0 | 25 · 40,000 | 20 · 32,000 | 203 · 409,000 | 95 · 118,000 | 53 · 59,000 |
| GET 2 KB of JSON ×1000 | 9.4 · 0 | 27 · 47,000 | 21 · 39,000 | 203 · 435,000 | 96 · 127,000 | 56 · 68,000 |
| POST 1 KB ×1000 | 9.2 · 0 | 22 · 32,000 | 20 · 25,000 | 258 · 523,000 | 110 · 147,000 | 60 · 65,000 |
| GET 13 B, 16 at a time ×1600 | 15 · 19 | 64 · 64,000 | 46 · 51,000 | 303 · 802,000 | 257 · 191,000 | 204 · 96,000 |
| GET 100 MB | 7.4 · 0 | 8.1 · 40 | 8.3 · 32 | 22 · 19,000 | 240 · 205,000 | 13 · 1,342 |
| GET 100 MB, chunked | 25 · 0 | 42 · 40 | 41 · 32 | 122 · 204,000 | 249 · 212,000 | 57 · 6,715 |
| GET 100 MB, gzip | 103 · 0 | 145 · 48 | 139 · 39 | 98 · 1,041 | 413 · 127,000 | 255 · 5,846 |
| POST 100 MB | 16 · 1 | 26 · 35 | 22 · 28 | 15 · 3,621 | 18 · 204 | 15 · 68 |
| **TLS 1.3** | | | | | | |
| GET 13 B ×1000 | 9.7 · 0 | 30 · 55,000 | 22 · 36,000 | 210 · 400,000 | 103 · 129,000 | 55 · 65,000 |
| GET 100 MB | 44 · 0 | 228 · 38,000 | 51 · 6,437 | 83 · 87,000 | 257 · 249,000 | 70 · 15,000 |
| POST 100 MB | 31 · 1 | 319 · 58,000 | 59 · 19,000 | 32 · 6,467 | 32 · 4,195 | 27 · 6,479 |
| **HTTP/2** | | | | | | |
| GET 13 B ×1000 | 12 · 1,000 | 37 · 86,000 | 30 · 68,000 | 216 · 398,000 | 121 · 165,000 | 69 · 100,000 |
| GET 13 B, 16 at a time ×1600 | 21 · 1,619 | 381 · 138,000 | 64 · 109,000 | 226 · 616,000 | 173 · 220,000 | 106 · 151,000 |
| GET 100 MB | 46 · 1 | 226 · 48,000 | 54 · 8,147 | 86 · 115,000 | 359 · 373,000 | 73 · 41,000 |
| POST 20 MB | 7.7 · 1 | 64 · 14,000 | 14 · 4,864 | 11 · 9,487 | 8.2 · 1,135 | 5.0 · 1,418 |
| **HTTP/3** | | | | | | |
| GET 13 B ×1000 | 19 · 4,001 | – | 35 · 59,000 | 239 · 481,000 | – | – |
| GET 100 MB | 62 · 8 | – | 67 · 60 | 125 · 174,000 | – | – |
| POST 20 MB | 17 · 6 | – | 46 · 59 | 15 · 11,000 | – | – |

- **Small requests are where swurl is furthest ahead**: 38 to 49 µs on a kept connection by every protocol, against 68 to 85 for the better libcurl, 74 to 91 for AsyncHTTPClient's
  better half, and 200 to 257 for URLSession. Most of what's left is nginx and the two switches between processes: swurl's own CPU time is 8 to 19 µs.
- **Large downloads are ties** in time between swurl, brew's libcurl, URLSession, and NIO's sockets: the server sets the pace. swurl uses the least CPU time for all of them but gzip,
  where URLSession is level with it.
- **Where swurl is behind: uploads from memory.** 100 MB of plain POST takes it 16 ms, URLSession 13 and NIO 15; 20 MB over HTTP/3 33 ms to URLSession's 30; and over HTTP/2, level in time,
  it takes 7.7 ms of CPU time to NIO's 5.0. With TLS it's level with URLSession, and NIO uses less CPU time (27 ms to 31).
- **Several at a time**: swurl and libcurl, whose calls block, use 16 threads and 16 connections, over HTTP/2 too; URLSession and AsyncHTTPClient use 16 tasks,
  which over HTTP/2 can share a connection. swurl can't put several requests on one HTTP/2 connection.
- **AsyncHTTPClient's default is its slow half here**: on Network.framework 100 MB comes in 200,000 allocations and takes 172 ms, where NIO's sockets take 14 to 17.
- **swurl allocates once a request over HTTP/2 and four times over HTTP/3**, never over HTTP/1.1 (gated: `Allocations:GET_small`, `GET_100_MB`, `GET_100_MB_chunked`, `Response`, `Request_head`,
  against a server in the same process).
- **A connection for each request has to be measured apart** (`./fresh-connections`): the kernel keeps closed ones for 30 seconds, and `connect` slows as they gather, from 44 µs with none
  to 185 µs after two thousand, in bare C too. In the two baselines whoever ran last, swurl, seemed to take 450 to 690 µs; with the others' gone, everyone's two rounds agree.
- **In chunks nginx sets the pace** (about 80 ms to make them), so everyone ties; the CPU time tells them apart, 25 ms to URLSession's 122. Against a server in the same process with
  its chunks made beforehand, swurl took 16 ms and URLSession 72.
- **What changed since the comparison before this one**: URLSession counts large bodies in a delegate, where `data(from:)` gathered them; brew's libcurl is beside macOS's; and the server is a
  process of its own, which costs every small request two switches.

## 2026-12-23: Launching

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5–20. `swurl -s http://127.0.0.1:18081/small` (13 bytes from a local
nginx): millions of retired instructions by `/usr/bin/time -l`, the fewest of 41 launches, two rounds. Nearly all of it is the launch. Cycles
and times varied too much under this load to compare.

| M instructions | Round 1 | Round 2 | Imported symbols |
|---|--:|--:|--:|
| before HTTP/3 and TLS 1.2 | 45.53 | 45.51 | 1,024 |
| with HTTP/3, before this | 45.68 | 45.66 | 1,027 |
| now, with HTTP/3 and TLS 1.2 | 42.28 | 42.27 | 934 |
| `/usr/bin/curl` | 44.03 | 43.95 | |

So 3.4 M less, and 1.7 M under curl; the goal was 2 M under. (Two more rounds, five minutes later: 42.24 and 41.96, curl 44.11 and 44.28.) Linking HTTP/3 and QUIC cost 0.15 M. The program is 7.3 MB, from 10.0.

What each step gave, measured on the tree before HTTP/3:

| Step | M instructions |
|---|--:|
| Options declared so that the parser can put off defining them | −1.05 |
| No `EnumerableFlag` for HTTP's version | −0.9 |
| `-internalize-at-link`, our modules | −0.75 |
| `-internalize-at-link`, the parser's module | −0.3 to −0.45 |
| Seven libSystem functions fewer | −0.25 to −0.5 |

- **The parser makes a definition only when the command line names it, if it can read the names from the attribute.** `@DirectParsing` can't with
  `allowingJoined:`, `inversion:`, or two long names, so nearly all of 95 options were defined at every launch. `Arguments` already took joined
  values apart; now it settles `--no-` forms and the several versions too, and the declarations are plain.
- **An `EnumerableFlag`'s default is described with `String(describing:)`**: a `Mirror`, and searches through every conformance in the program. That
  was a quarter of the parse.
- **swiftc marks every public function as used** (`.no_dead_strip`), so `-dead_strip` kept every public function of every library.
  `-Xfrontend -internalize-at-link` stops it. It's in `mise run build` only: a plain `swift build -c release` is about 1.1 M slower to launch.
- **A libSystem symbol costs about 39 K instructions to bind**, a libswiftCore one about 10 K: `time`, `gettimeofday` (`Timestamp.now`), `nanosleep`
  (`poll`), `access` (`stat`), `arc4random_uniform`, `fma`, and `in6addr_loopback` had stand-ins the program imports anyway, or needs no import for.

Before HTTP/3, once the version's flag was gone: `main` reached at 39.3 to 39.6 M, parsing 2.4, making the `Session` 0.1 to 0.2, the transfer and the end 0.8.

Without effect, or not done:

- `-conditional-runtime-records`: nothing. The records of types and conformances stay marked as used in the object files, and keep whatever they name.
- `-disable-reflection-metadata`: about −0.3 M, not used: a release build would then print a type's name where a message interpolates an
  enumeration (`TLSAlert`), and the tests, in debug, wouldn't show it.
- Leaving out the `urls` argument, or `--data-ascii`: within the noise.
- `HTTPContentDecoder` holds BytesCompression's `Decompressor`, and so every codec: megabytes, but only some eight imports of their own. Not changed.
- Foundation, which only the parser needs: the same small program with 90 options takes 36.0 M with the parser as it is and 22.8 M with a copy of the
  parser that has no Foundation, 13.2 M less. (Done on 2026-12-26: `../swing/RESULTS.md`, "without Foundation".)
