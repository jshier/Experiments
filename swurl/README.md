# swurl

curl in Swift: the same command line, output, messages, and exit codes for HTTP, HTTPS, and WebSockets, on HTTPBytes and the Bytes libraries.
Everything from the TLS handshake to the decompressors is Swift; macOS gives it sockets and files.

```sh
mise run build
.build/release/swurl https://example.com
.build/release/swurl -sSL --compressed -o page.html https://example.com
.build/release/swurl --json '{"a": 1}' http://localhost:8080/post
swurl --help              # the most used options; --help tls, --help -o, --help all
```

It speaks HTTP/1.1, HTTP/2 (agreed on with TLS, as curl does), HTTP/3 over QUIC (`--http3`, `--http3-only`), and TLS 1.2 and
1.3. An option it doesn't have is refused, never ignored (those curl itself ignores, `--sslv3` and the like, are ignored with its warning; those of other protocols, which do nothing for HTTP in curl either, without one). What differs from curl on purpose:

- `~/.curlrc` isn't read; `-K FILE` reads one.
- Of TLS 1.2 only what's still safe is spoken: ECDHE with AES-GCM or ChaCha20-Poly1305. Older servers are refused.
- HTTP/3 doesn't go through proxies, nor is it spoken to one.
- With `--proxy-http2`, a 407 to a tunnel is answered on the same connection (curl gives up with 7), and requests for `http://` URLs share the proxy's connection, where curl makes one for each.
- The trusted roots are macOS's (those in `/etc/ssl/cert.pem`, then the system's own, the keychain's included), or else what `--cacert`, `--capath`, `CURL_CA_BUNDLE`, `SSL_CERT_FILE`, and
  `SSL_CERT_DIR` name; `--ca-native` asks macOS besides those. With `--crlfile` and no roots named, only the file's count: macOS can't be given lists.
- `--crlfile` (and `--proxy-crlfile`, which is the same file unless it's given) wants a list from every issuer up to and with the root, as curl's does. A list signed by another key is
  a certificate problem (60; curl says 35), and it works without `--cacert`, where brew's curl refuses it. `--cert-status` wants an OCSP response from the server, `--doh-cert-status` from the one that looks names up.
- `-1`, `--tlsv1.0`, and `--tlsv1.1` are taken, as the oldest version allowed, but TLS 1.2 is the oldest there is.
- `--tls-earlydata` sends only GET, HEAD, OPTIONS, and TRACE without a body (curl sends a POST early, too), over every version of HTTP and with `-Z`; an answer of 425 is asked for again. (Whoever records early data
  can send it to the server again.) TLS sessions are resumed within a command, unless `--no-sessionid`; there's no `--ssl-sessions`.
- `-v` shows the server's certificate as curl does, and also if it was refused, where curl mostly has none to show; so do `%{certs}` and `%{num_certs}`. `%{certs}` has each certificate's names, numbers, algorithms, dates, and PEM, not its extensions, key, and signature.
- A file that `SSLKEYLOGFILE` names is made for its owner alone; curl's is for everybody the umask lets.
- `-vv` and more show the numbers of transfers and connections, times, and bodies, as curl's do, but not what goes on inside.
- NTLM isn't there. (Basic, Digest with MD5, SHA-256, and SHA-512/256, Negotiate, bearer tokens, and `--aws-sigv4` are.)
- `--negotiate` shows its token only to the host that was asked first, and never to an address, with `--location-trusted` too. Without a ticket `--anyauth` goes on to what else the server takes.
- Of a WebSocket (`ws://`, `wss://`) the messages are written, as in curl, but not what the server says as it closes (curl writes the code's two bytes and the reason after them) or in a pong. A close is
  answered, a server whose `Sec-WebSocket-Accept` is wrong is refused (8), text that isn't UTF-8 is an error (56), `-b` is sent, and a 401 to `--digest` is answered.
- A client certificate's key is ECDSA's, Ed25519's, or RSA's, in PEM, DER, or PKCS #12 (`--cert-type P12`; also with the RC2 that macOS's exports use, which brew's curl can't read); not a key marked for RSA-PSS only.
- There's no public suffix list: cookies for `co.uk` and its like are refused by a rule, those for `github.io` aren't.
- With `-Z`, a server that ends each HTTP/2 or HTTP/3 connection after so many requests (nginx's `keepalive_requests`) is asked until all of them are done; curl fails some with 56 or 95.
- In a file of URLs (`--url @FILE`) blanks around a URL and Windows' line ends aren't part of it, and `-o -` is standard output for one of them, too.
- `--help -o` shows the option's line in the list; there's no manual (`man curl` is as good).
- A response whose head is cut off is an error (56).
- International host names are taken whatever the locale is, and shown in the form DNS has them (`xn--…`): by `%{url_effective}`, `-v`, and `Referer` too, where curl has what was typed.
- After `--next` another `--ip-tos` has a connection of its own; curl goes on with the one it has, whose packets ask for what was asked first.
- `-H 'Expect: …'` isn't sent again to a server that refused it with a 417: its next answer counts, where curl asks up to fifty times.

`swurl --generate-completion-script bash` (or `zsh`, `fish`) prints completions for its options; the Homebrew cask installs them.

`mise run test` runs the tests with a [Firewalk](https://github.com/Alamofire/Firewalk) of their own, `mise run compare` times
swurl against curl. How it works: [ARCHITECTURE.md](ARCHITECTURE.md). Numbers: [RESULTS.md](RESULTS.md).
