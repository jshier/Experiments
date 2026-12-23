# swurl: results

`mise run compare` makes the first tables, `mise run libraries` the second, and `mise run bench` checks the gates. How it's built: [ARCHITECTURE.md](ARCHITECTURE.md).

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
  parser that has no Foundation, 13.2 M less.
