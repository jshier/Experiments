# WebSocketComparison

This repository's WebSockets against others': HTTPBytes' connection without I/O (`WebSocket`), and swurl's blocking client and loop on it. The numbers, and what they
mean, are in [RESULTS.md](RESULTS.md).

```sh
./compare                      # everything, two rounds of 300 ms each: about two minutes once it's built
./compare --rounds 5 servers   # memory, servers, clients, tls, idle: any of them
./compare --no-build clients
./conformance                  # Autobahn's testsuite against the client and the server
```

`compare` needs Homebrew's `cargo` or rustup's, `node`, `openssl`, `curl`, and `coreutils` (`gtimeout`). The first run downloads and builds the others, all pinned, into
ignored folders: `.build-cxx` (uWebSockets, by its tag), `.build-rust` (`Rust/Cargo.lock`), `Node/node_modules` (`package-lock.json`), `.build` (SwiftNIO). On a new clone swift-argument-parser's mirror has to
be set first, as for swurl (its `ARCHITECTURE.md`).

## Who

| | In memory | Server | Client |
|---|---|---|---|
| HTTPBytes and swurl | x | the loop | blocking, and the loop; TLS |
| uWebSockets (C++) | its parser and `formatMessage` | x | |
| fastwebsockets, tokio-websockets, sockudo-ws, tungstenite (Rust) | x | x | all but sockudo-ws; TLS by rustls |
| `ws` (Node) | its `Receiver` and `Sender` | x | x; TLS |
| SwiftNIO | | x | x |
| libcurl, URLSession, Node's own client | | | x; TLS for libcurl |

## What's measured

- **memory**: the bytes of many messages, received or framed, over and over, without a socket: nanoseconds and instructions a message (Node tells of no instructions). Each
  gives the message to a callback, and what a role must do is in it: a server unmasks, a client masks with new keys, text is checked. Libraries that don't, or do otherwise,
  are named in the results.
- **servers**: an echo server of one thread each, driven by `Cxx/ws-load.c`: one thread, `kqueue`, frames made beforehand, answers counted by their bytes and not looked at.
  Messages a second; and, asked of the system (`proc_pid_rusage`), CPU time, instructions, system calls, and peak memory of the server's process. The last row of a table is
  the generator against a server that doesn't look at frames: what the generator itself can do.
- **clients**: each against uWebSockets' echo server, which counts the messages in memory that's shared with the sampler, so that no client counts for itself. One message in flight,
  64, 1,000 connections with one each, and messages of 1 MB.
- **tls**: the same over TLS 1.3, with a certificate made for it; uWebSockets on Homebrew's OpenSSL.
- **idle**: what a server's process has grown by for 1,000 connections that said something once.

Everyone takes a turn in every round, and the best of all rounds is told: times drift with whatever else the machine does, instructions and system calls hardly.

`HTTP3` isn't measured: a server of WebSockets over HTTP/3 (RFC 9220) by hyperium's `h3` and tungstenite, for swurl's tests of them (`cargo build --release` there, then
`ws-http3 PORT`, and `SWURL_HTTP3_WEBSOCKET_PORT=PORT swift test --filter HTTP3WebSocket` in swurl).

## Conformance

`conformance` runs Autobahn's 517 cases in its container image (Python 2; amd64, by Rosetta) through Apple's [`container`](https://github.com/apple/container), whose service must run.
The client gets to the fuzzing server through a Unix socket (`Autobahn/relay.py`), since the Local Network permission keeps a command line from the container's address; the
fuzzing client gets to the server at the host's address on the containers' network, 192.168.64.1, and nobody else does. Reports are in `.build-autobahn`.
