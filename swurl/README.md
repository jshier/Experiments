# swurl

curl in Swift: the same command line, output, messages, and exit codes for HTTP and HTTPS, on HTTPBytes and the Bytes libraries.
Everything from the TLS handshake to the decompressors is Swift; macOS gives it sockets and files.

```sh
mise run build
.build/release/swurl https://example.com
.build/release/swurl -sSL --compressed -o page.html https://example.com
.build/release/swurl --json '{"a": 1}' http://localhost:8080/post
swurl --help
```

It speaks HTTP/1.1, HTTP/2 (agreed on with TLS, as curl does), HTTP/3 over QUIC (`--http3`, `--http3-only`), and TLS 1.2 and
1.3. An option it doesn't have is refused, never ignored. What differs from curl on purpose:

- `~/.curlrc` isn't read.
- Of TLS 1.2 only what's still safe is spoken: ECDHE with AES-GCM or ChaCha20-Poly1305. Older servers are refused.
- `--http3` tries QUIC first and TCP after it, not both at once; HTTP/3 doesn't go through proxies.
- The trusted roots are those in `/etc/ssl/cert.pem`, `--cacert`, `CURL_CA_BUNDLE`, or `SSL_CERT_FILE`; roots added to the keychain
  need `--cacert`.
- There's no public suffix list: cookies for `co.uk` and its like are refused by a rule, those for `github.io` aren't.
- A response whose head is cut off is an error (56).

`mise run test` runs the tests with a [Firewalk](https://github.com/Alamofire/Firewalk) of their own, `mise run compare` times
swurl against curl. How it works: [ARCHITECTURE.md](ARCHITECTURE.md). Numbers: [RESULTS.md](RESULTS.md).
