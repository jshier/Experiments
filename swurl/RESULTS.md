# swurl: results

`mise run compare` makes the first table, `mise run bench` checks the gates. How it's built: [ARCHITECTURE.md](ARCHITECTURE.md).

## 2026-12-23: whole programs against curl

Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 5–8. swurl by `mise run build`, macOS's curl (`/usr/bin/curl`), and brew's (8.24.0, OpenSSL,
ngtcp2), against nginx on the loopback interface; `./compare --rounds 5`, the programs taking turns. Each figure is the least of 5 rounds (25 for the small ones):
wall time, CPU time, and instructions. The files are random bytes, but for `chunked` and `gzip` (100 MB of text) and `post`.

| | swurl | macOS's curl | brew's curl |
|---|--:|--:|--:|
| **HTTP/1.1** | | | |
| GET, 13 bytes | **54.4 M** | 56.5 M | 119 M |
| 100 GETs, one connection | 0.01 s, **70.8 M** | 0.02 s, 96.4 M | 0.02 s, 155 M |
| 1 GB to a file | **0.17 s**, 0.14 s, 1.08 G | 0.33 s, 0.28 s, 2.89 G | 0.30 s, 0.27 s, 2.9 G |
| 1 GB to `/dev/null` | 0.16 s, **0.07 s**, 0.46 G | **0.15 s**, 0.11 s, 0.91 G | 0.16 s, 0.11 s, 0.93 G |
| 1 GB through a pipe | **0.16 s**, 0.14 s, 1.0 G | 0.29 s, 0.28 s, 2.95 G | 0.30 s, 0.29 s, 3.02 G |
| 100 MB in small chunks | 0.07 s, 0.02 s, **0.16–0.27 G** | 0.06 s, 0.02 s, 0.31 G | 0.07 s, 0.03 s, 0.35 G |
| 100 MB of gzip, decoded | **0.12 s**, 0.11 s, 1.05 G | 0.20 s, 0.19 s, 1.86 G | 0.21 s, 0.20 s, 1.93 G |
| 1 GB uploaded | **0.17 s**, 0.15 s, 1.39 G | 0.27 s, 0.26 s, 2.16 G | 0.28 s, 0.28 s, 2.22 G |
| 20 MB of `--data-binary` | 0.01 s, **75 M** | 0.01 s, 152 M | 0.02 s, 214 M |
| **TLS 1.3, the certificate checked** | | | |
| GET, 13 bytes | **57.6 M** | 64.4 M | 131 M |
| 100 GETs | 0.01 s, **75.2 M** | 0.02 s, 108 M | 0.02 s, 168 M |
| 1 GB to `/dev/null` | **0.59 s**, 0.42 s, 4.6 G | 2.32 s, 2.31 s, 26.4 G | 0.64 s, 0.53 s, 5.6 G |
| 1 GB to a file | **0.55 s**, 0.52 s, 6.4 G | 2.70 s, 2.67 s, 29.8 G | 0.64 s, 0.62 s, 8.0 G |
| 1 GB uploaded | **0.45 s**, 0.44 s, 5.1 G | 3.17 s, 3.16 s, 28.4 G | 0.66 s, 0.65 s, 6.7 G |
| **HTTP/2** | | | |
| GET, 13 bytes | **57.8 M** | 64.6 M | 132 M |
| 100 GETs | 0.01 s, **76.9 M** | 0.02 s, 114 M | 0.02 s, 175 M |
| 1 GB to `/dev/null` | **0.63 s**, 0.45 s, 4.9 G | 2.41 s, 2.40 s, 27.3 G | 0.69 s, 0.59 s, 6.2 G |
| 1 GB to a file | **0.63 s**, 0.58 s, 6.8 G | 2.88 s, 2.85 s, 32.3 G | 0.86 s, 0.84 s, 10.2 G |
| 20 MB uploaded | **0.01 s**, 150 M | 0.08 s, 651 M | 0.03 s, 286 M |
| **HTTP/3** | | (has none) | |
| GET, 13 bytes | **58.9 M** | | 135 M |
| 100 GETs | 0.01 s, **83.9 M** | | 0.02 s, 176 M |
| 1 GB to `/dev/null` | **1.04 s**, 0.69 s, 7.1 G | | 1.20 s, 0.84 s, 8.6 G |
| 1 GB to a file | **1.15 s**, 0.95 s, 9.2 G | | 1.22 s, 1.04 s, 12.5 G |
| 20 MB uploaded | **0.03 s**, 205 M | | 0.07 s, 612 M |

swurl peaks at 2.3–4.4 MiB, the curls at 2.8–4.8 MiB, and at 44 MiB with `--data-binary`, which they read whole.

- **The small rows include about 12 M instructions of the shell that starts each program.** Without it a small GET is 42.1 M against 44.2 M ("Launching", below): nearly all of it is
  the launch, so that's the only thing left to win there.
- **`chunked` has no single number**: the same program took 157 M to 248 M, by how many reads the timing cut the transfer into. The curls' vary less, being slower than the
  server.
- **1 GB to nowhere takes as long as nginx does**: every client waits for it. swurl uses 0.07 s of CPU for it.
- **HTTP/3 uploads were behind** (0.11 s against 0.09 s) until QUIC looked for larger datagrams. On the loopback interface swurl allows itself 9,216 bytes, which ngtcp2
  doesn't. With 1,452, as on a real network, both send 15,080 datagrams, and swurl takes 0.06–0.07 s of system time to curl's 0.04 s: its `send` calls cost more,
  spread out where ngtcp2's come in bursts. That's the one place where curl is clearly ahead.
- **macOS's curl is slow with TLS** because its LibreSSL is; brew's, on OpenSSL, is the one to beat.
- **Look at `%{size_upload}`**: the first `post` row compared two uploads of an empty file, and over HTTP/2 and HTTP/3 a server that answers early ends the upload (`/keep` in
  `compare` reads it all first).

In one process, on a kept connection, a GET allocates nothing (gated: `Allocations:GET_small`, `GET_100_MB`, `GET_100_MB_chunked`, `Response`, `Request_head`); the server's work is in these
figures (baselines `second`, `merged`):

| | swurl | libcurl | URLSession |
|---|--:|--:|--:|
| GET, 13 bytes | 18–21 µs, 0 mallocs | 65 µs, 39 | 184–205 µs, 400 |
| GET 100 MB | 14–16 ms, 0 mallocs | 15–18 ms, 43 | 23–24 ms, 12,000 |
| GET 100 MB in chunks | 16 ms, 0 mallocs | 19–20 ms, 44 | 72–73 ms, 596,000 |
| POST 100 MB | 15–20 ms, 1 malloc | 44 ms, 44 | |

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
