# Peers: who speaks what

Seen on 2026-12-27 on loopback: `echo` of every client (a stream and a datagram, back as they were), and the bytes by `wt-probe`. What comes from reading sources is marked so.
web-transport-quinn 0.15.1 (web-transport-proto 0.8.1, quinn-proto from `Rust/Cargo.lock`), wtransport 0.7.2, webtransport-go 0.14.0 on quic-go 0.66.0, @fails-components/webtransport 1.6.14 on Node 26.15.1, Chrome 159.

## Starting the servers

```sh
./build                                                       # rust go probe node: any of them alone
.build/rust/release/wt-server 29200 /path/rust.cert           # RUST_LOG=web_transport_quinn=debug: each client's SETTINGS
.build/bin/wt-server-go [--log] 29201 /path/go.cert           # --log: each client's SETTINGS, `:protocol`, headers
.build/bin/wt-probe client 127.0.0.1:29200                    # a server's transport parameters and SETTINGS, as bytes
.build/bin/wt-probe server 29202 /path/probe.cert             # the same of whichever client connects
```

Each prints `ready` once it listens on 127.0.0.1. The certificate's file has its SHA-256 in hexadecimal on the first line, then the PEM (`head -1 FILE` is the hash).
P-256, valid for 10 days, for `localhost` and 127.0.0.1, new at each start.

## The matrix

| Client | `:protocol` | Rust server (web-transport-quinn) | Go server (webtransport-go) |
|---|---|---|---|
| web-transport-quinn | `webtransport-h3` | works | works |
| wtransport | `webtransport` | works | works |
| webtransport-go | `webtransport-h3` | **no**: "server didn't enable QUIC stream reset partial delivery" | works |
| Node (quiche) | `webtransport` | works | works |
| Chrome 159 | `webtransport` | works | works |

**`reset_stream_at`**: webtransport-go's server doesn't ask it of a client (web-transport-quinn, wtransport, Node, and Chrome have none and are served). Its client does ask it of a server, and also
WT_ENABLED (0x2c7cf000) other than 0, ENABLE_CONNECT_PROTOCOL, and H3_DATAGRAM (sources). So there's one peer with RESET_STREAM_AT: webtransport-go. **Nobody has draft 17's 0x20b8933b.**

## The servers

| SETTINGS | Rust | Go |
|---|--:|--:|
| ENABLE_CONNECT_PROTOCOL (0x08) | 1 | 1 |
| H3_DATAGRAM (0x33) | 1 | 1 |
| H3_DATAGRAM, draft 04 (0xffd277) | 1 | |
| MAX_FIELD_SECTION_SIZE (0x06) | 16,384 | 1,048,576 |
| WT_ENABLED, drafts 15 and 16 (0x2c7cf000) | 1 | 1 |
| WT_MAX_SESSIONS, draft 14 (0x14e9cd29) | 1 | 2^62 - 1 |
| WEBTRANSPORT_MAX_SESSIONS, 07 to 13 (0xc671706a) | 1 | |
| ENABLE_WEBTRANSPORT, to 06 (0x2b603742) | 1 | 1 |
| WEBTRANSPORT_MAX_SESSIONS, to 06 (0x2b603743) | 1 | |
| WT_INITIAL_MAX_DATA, _STREAMS_UNI, _STREAMS_BIDI (0x2b61, 0x2b64, 0x2b65) | | none (its `Config` could) |

Neither names QPACK settings (so 0: no dynamic table). The order of Rust's settings changes from connection to connection.

| Transport parameter | Rust | Go |
|---|--:|--:|
| max_datagram_frame_size (0x20) | 65,535 | 16,383 |
| reset_stream_at (0x1d), empty | no | yes |
| reset_stream_at before draft 08 (0x17f7586d2cb571), empty | no | yes |
| initial_max_data (0x04) | 64 MB | 64 MB |
| initial_max_stream_data, all three (0x05 to 0x07) | 32 MB | 32 MB |
| initial_max_streams_bidi, _uni (0x08, 0x09) | 10,000 | 10,000 |
| max_udp_payload_size (0x03) | 1,472 | 1,452 |
| max_idle_timeout (0x01) | 30 s | 30 s |
| max_ack_delay (0x0b) | default | 26 ms |
| active_connection_id_limit (0x0e) | 5 | 4 |
| others | min_ack_delay (0xff04de1b), grease_quic_bit (0x2ab2), a grease one | a grease one |

What each asks of a client (sources):

- Rust: H3_DATAGRAM (or 0xffd277) = 1, and one of WT_ENABLED, 0x14e9cd29, 0xc671706a, 0x2b603742. With draft 17's 0x20b8933b alone it's `WebTransportUnsupported`.
  **The client's first one-way stream must be the control stream** (it takes whichever is first and refuses another type), its first frame but for grease SETTINGS, and the
  first two-way stream the CONNECT: no other request before it, and one session a connection. `:protocol` may be either name.
- Go: H3_DATAGRAM = 1; no WebTransport setting is looked at. `:protocol` may be either name. A second session on a connection only with session flow control on both ends, which this server doesn't offer.

Both map application error codes from 0x52e4a40fa8db. Go: WT_SESSION_GONE 0x170d7b68, WT_BUFFERED_STREAM_REJECTED 0x3994bd84.

## The clients

| | SETTINGS of WebTransport and datagrams | max_datagram_frame_size | Key exchange with `wt-probe` (Go's TLS) |
|---|---|--:|---|
| web-transport-quinn | as its server | 65,535 | X25519MLKEM768 |
| wtransport | 0x33, 0x2b603742, 0xc671706a = 1 | 65,535 | P-384 |
| webtransport-go | 0x33, 0x2c7cf000 | 16,383, with reset_stream_at (both numbers) | X25519MLKEM768 |
| Node (quiche) | 0x33, 0xffd277, 0x2b603742, 0xc671706a = 16 | 65,536 | X25519MLKEM768 |
| Chrome 159 | 0x33, 0xffd277, 0x2b603742 | 65,536 | X25519MLKEM768 |

Chrome and Node also send QPACK_MAX_TABLE_CAPACITY 65,536 and QPACK_BLOCKED_STREAMS 100, a grease setting and frame, and the header `sec-webtransport-http3-draft02: 1`: offered settings of several
drafts by both servers, Chrome 159 speaks the oldest. Its limits: 15 MB for the connection, 6 MB for a stream, 100 two-way and 103 one-way streams; no reset_stream_at.
