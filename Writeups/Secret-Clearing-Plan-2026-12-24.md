# Clearing keys and passwords: audit, design, and plan (2026-12-24)

What was asked: find every key that has to be cleared, and clear it. Two audits read the source (BytesCrypto's primitives; the archive packages, swurl, and
SocketStream), and a scanner looked at what was really left in memory, since the compiler makes copies that no source line shows.

## What was found

**By the scanner** (`Bytes/Benchmarks/SecretScan`: runs an operation, then searches all of the process's writable memory for the secret, which it only knows masked):

| Operation | Left after it was over, in 8-byte words |
|---|---|
| QUIC connection | application keys and header keys on the heap (client 63 + 25, server 63 + 25), hundreds of words on the stack |
| TLS 1.3 handshake | traffic secrets and keys on the stack (one key schedule: 397 words; AES-256: 456) |
| TLS 1.2 handshake | client key schedule 491, master secret 53, on the stack |
| TLS handshake, certificate refused | 314, on the stack |
| HKDF, PBKDF2, scrypt, AES modes, ChaCha20-Poly1305, QUIC masks, ECDSA, ECDH, Ed25519, X25519 | 4 to 235, on the stack |

**By reading:**

- *No clearing at all*: QUIC's keys; TLS record keys once connected; HPKE contexts; RSA and Ed25519 private keys; 7z, StuffIt, and AEA passwords and keys kept for an
  archive's life; swurl's credentials.
- *Clearing that missed a path*: errors thrown before a `defer` was reached; connections dropped in the middle of a handshake.
- *Copies the clearing couldn't see*: arrays that grew (`KeyDerivationCache`, credential strings), and stack frames.
- *Not memory at all*: swurl hid passwords from `ps` only if `-u`, `--proxy-user`, or `--oauth2-bearer` was among the options; `--pass` alone stayed visible.

## Design

1. **`SecretCell<Value>`**: a value kept in place in a noncopyable owner, which clears itself in its own `deinit`. A noncopyable structure's `deinit` can't change its fields, so an
   owner can't do it; a cell can, because it has a raw layout and so an address. No allocation: keys in sealers, openers, and packet spaces are under zero-malloc gates.
2. **`SecretBox<Value>`**: the same on the heap, shared by copies, for long-lived private keys in copyable types. `SecretBytes` stays for bytes of any length, and compares in
   constant time.
3. **`erasingDeadStack(depth:_:)`**: runs an operation in a frame of its own and clears the stack below afterwards. The only way to reach the compiler's copies. Once per operation, at its
   outermost call; not on paths taken per message or record.
4. **Owners clear themselves** rather than have a `close` somebody must call; explicit `wipe()` where a value is copyable and stays inline.

What was decided against: a heap box per key (mallocs per connection and per entry); clearing after every record (0.4 µs each, and the key is in use anyway); `mlock` (nothing here
keeps secrets for long enough to be swapped, and the limit is per process).

## What it doesn't promise

- Copies a caller makes: a `sharedSecret`, a `rawRepresentation`, a password as `String`.
- Copies on another thread's stack, if a connection moves between threads: only the thread it ends on is cleared. (Lanes that seal in parallel clear their own.)
- Registers, and what the system spills of them.
- Padding: a structure made on a stack where a secret was can carry up to seven bytes of it between its fields.
- A process that's killed, or leaves by `_exit`.

## Work

| Part | What | Where |
|---|---|---|
| Shared | the three pieces, tests, the scanner | BytesCrypto |
| TLS, QUIC | record protection, the handshake's secrets in one cell, packet keys, key updates, closing | BytesCrypto, BytesTLS, BytesQUIC |
| Primitives | private keys, HPKE, `KeyDerivationCache`, PEM, KDFs, `wipe()` on every cipher | BytesCrypto |
| Archives | passwords and keys of 7z, RAR, StuffIt, AEA, ZIP; the tools' typed passwords | Native*, NativeArchives, UnwrapCommand |
| Clients | swurl's credentials and `ps`, SocketStream's shared secret | swurl, SocketStream |

Done when: the scanner finds nothing after any operation, stack included; every malloc, codegen, and constant-time gate holds; every package's tests pass. Results are in
`Bytes/Benchmarks/RESULTS.md`.

## Outcome

Done the same day, everything in the table above. The heap is clean after every operation scanned, and so is the stack below the caller, but for ML-KEM (4 words, not traced), QUIC's header masks used by themselves (in a connection they're
clean), and now and then a word while a TLS connection is still open. The numbers, before and after, are in `Bytes/Benchmarks/RESULTS.md`; a handshake takes about 3% more instructions, records and packets none.

- **The review found** (all fixed): QUIC's send keys kept after a connection closed by its timeout; TLS 1.2's keys kept after a failed handshake; key updates and early data whose secrets were in the very frame that cleared the stack; QUIC's
  previous receive keys kept past their time when no late packet came; a release link that failed.
- **The scanner found**, given those scenarios, one more copy on the stack of a QUIC connection closed by its timeout.
- **Changed besides**: swurl hides every secret option from `ps`, as brew's curl does (29 spellings compared); credentials go to HTTP/2 and HTTP/3 as never indexed, so they stay out of the compression table; a RAR password that differs only in Unicode
  normalization is a different password now.
- **Checked only by reading**: swurl's `-Z`, proxies, SOCKS, and client certificates (its other paths were scanned: the password was found in ten of ten scenarios before, none after); the archive packages but RAR's reader and ZIP's failed start,
  which have tests.
- **Not cleared, on purpose**: passwords handed over as `String`, `HMAC`'s inner digest (it gives away neither key nor MAC, and costs 4% of a short one), HTTP/2 output not yet sent when a connection dies.
