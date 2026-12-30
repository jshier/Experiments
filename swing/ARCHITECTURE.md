# swing's design

Decisions and their reasons. The plan they came from, and its review: `../Writeups/Swing-Plan-2026-12-25.md`. Numbers: `RESULTS.md`. The reference is the `/sbin/ping` of macOS 27.3.1; where Apple's published source says something
else, the program is right (it has no IPsec: `-P` is taken, and nothing else). For IPv6 it's `/sbin/ping6`.

## Where things are

| Piece | Module |
|---|---|
| Waiting (`EventQueue`: packets, timers, signals), one datagram with what the system says about it (`DatagramReceiver`), a call left behind when a signal comes first (`BlockingCall`), options and addresses of sockets (`SocketOptions`, `SocketAddress`), names of classes of service (`DifferentiatedServices`), broadcast addresses (`NetworkInterfaces`) | Bytes: BytesSockets |
| `getopt_long`'s reading of a command line (`CommandLineReader`), the first wrong value (`ValueFailures`), numbers as `strtoul`, `strtol`, and `strtod` read them (`CNumber`); swerf uses them too | Bytes: BytesCommandLine |
| The checksum (`InternetChecksum`), numbers with C's rounding | Bytes |
| Packets, what's counted, what's said, and when, for IPv4 and IPv6: `PingSession`, which is given the time and the packets and does no I/O | `SwingCore` |
| Options, the socket, names, the loop, exit codes | `SwingCommand` |

`PingSession` without a socket is what makes lost, late, forged, and doubled packets, clock steps, and floods testable without waiting and without root.

## One packet

Two waits (for the answer, and for the next one's turn), `sendmsg`, `recvmsg`, `write`: what ping does, and nothing is allocated (gated in `Benchmarks`).

- **Its checksum is the payload's, made once, and 16 bytes'**: only the number and the time change. A sweep makes it anew for each size.
- **Everything there is to say goes into one array**, written at once before the next wait. Two arrays take turns, so neither is copied.
- **What came back is compared 16 bytes and more at a time**; only a packet that differs is looked at byte by byte.

## The command line

It's read twice. `Arguments` reads it as `getopt_long` would (letters joined, long names by their beginning, operands in between) up to the first thing that ends it, and spells what it found plainly (`--count=4`) for swift-argument-parser, which has the
options' types. So the first mistake in the line is the one told of, as in ping. `-k` and `-K` depend on each other's order and are kept beside it.

Then everything is checked in ping's order, part of it after the host has been looked up: with two mistakes it's the same one that's told of.

What the system doesn't give is told of as the call that failed: `socket` as in ping, `kqueue` for the waiting, where ping has nothing to say because it uses `select`.

## IPv6

`/sbin/ping` has none; macOS has `ping6`, whose letters mean other things (`-h` is its hop limit, `-m` its MTU, `-r` a bell). So swing keeps ping's letters, shows ping6's lines, and has no second name.

- **Which it is**: `-6` or `-4`, the last of them; else IPv6 for a host that is an IPv6 address (`fe80::1%en0` too), and for a name that has no IPv4 address but an IPv6 one. That's asked only after IPv4's lookup has failed, so every run that worked before is what it was. An IPv6
  `-S` alone doesn't decide it.
- **One `PingSession` for both.** The destination's family decides what a packet is (type 128, no checksum of ours: the system makes it, over the addresses too), what a socket hands over (a message without its IP header), and how lines are worded. An `Endpoint` is an address and its interface's name, and
  an `Envelope` what the system says of a packet; for IPv6 the hop limit and the traffic class come only in that. `ControlMessage6` has ICMPv6's messages.
- **The socket** is `SOCK_DGRAM` for everybody. Each such socket gets every answer that comes to this machine, and on loopback the requests: `ICMP6_FILTER` lets answers and the four errors through (all with root's `-v`), and the identifier is compared. Errors that routers send do reach such a socket
  (seen with "port unreachable" on loopback); only those with the beginning of one of our requests are shown, extension headers in front of it passed over.
- **The source** in the first line is what a UDP socket gets by `connect`, which sends nothing. With the same `-b`, `-C`, and `-I`.
- **Refused**, by name and with the usage error's code: `-M` and `-R` (nothing like them), `-r` (XNU's IPv6 doesn't look at `SO_DONTROUTE`), `-D` (`IPV6_DONTFRAG` is root's, and no router divides IPv6 packets), `-P` (nothing in ping either, which takes it).
- **`-I` is an interface's name**, for that's what IPv6 goes by; `-T` and `-m` are hop limits, `-z` the traffic class.
- **A name's address on a link** (`fe80::…`): `gethostbyname2` has the interface's number inside the address, from where it's taken. `getaddrinfo` has a field for it, but took five seconds for each `.local` name that has only IPv6 addresses. IPv4's own lookup of such a name takes as long before it says no: `-6` avoids that.

| | ping6 | swing |
|---|---|---|
| Data | 8 bytes | 56, as for IPv4; `-s 0` is allowed |
| Statistics | `--- ::1 ping6 statistics ---`, `std-dev`, often `nan` for one packet | ping's: `--- ::1 ping statistics ---`, `stddev`, `0.000` |
| No answer | nothing | `Request timeout for icmp_seq 0` |
| ICMPv6 errors | only with `-v`, which is root's | those about this run's packets, unless `-Q`; as ping does |
| Names of the hosts that errors come from | with `-H` | unless `-n`, as ping does |
| `(DUP!)` | right after `ms`, without a space | with one, at the line's end |
| Wrong data | the first byte that differs | that, and both packets, as ping; and a wrong length (with the 40 bytes of the header) |
| Packets that don't fit | divided for 1,280 bytes, whatever the way takes | as the system does it |
| Hop limit to a group | 64 | 1, as for IPv4; `-T` |
| Packets that can't be sent | `sendmsg: …` and `ping6: wrote …` | `sendto: …` |
| `-p` with `-q` | the pattern is shown | it isn't, as in ping |
| A sweep with `-c` | never ends | ends after so many of each size |
| An interface that isn't there (`fe80::1%nope`) | tries without one | "no such interface" |
| Node information (`-a`, `-N`, `-t`, `-w`), gateways, routing headers, `-m` | there | not there |

## Signals

They have a queue of their own, which is watched by the main one, and by a reverse lookup that takes long. The handler does nothing, but it's there: a `write` that waits for a reader returns when a signal comes. The first SIGINT ends the run with its
statistics, a second one ends the program.

## Not as ping

Found by running both over the same command lines, and by giving 40,000 made-up packets to both (ping's `pr_pack`, compiled from its source). Everything else is meant to be the same, byte for byte apart from times.

| | ping | swing |
|---|---|---|
| `--help`, `--version` | unrecognized options, and the usage | what each option does; `swing 1.0.0` (as the originals of swurl and swerf have them; mistakes are still answered with ping's usage) |
| Round trips | by the time of day, from the time that the answer brings back | by a clock that nobody sets, from when it left as remembered here; what the answer says only when it isn't one of the last 1,024 |
| How long to wait at the end | twice the longest round trip, whatever an answer claimed: a forged one makes it wait for minutes | twice the longest one measured here |
| `stddev` of one packet | often `nan` | `0.000` |
| Average of a sweep that begins under 16 bytes | over all answers, those without a time too | over those with a time |
| Answers with 8 to 15 bytes of data | the time in them is compared with the newest packet's, and may be "wrong" | not compared |
| Data that's shown as wrong | up to the length that was sent, what's in memory after the answer too | as far as the answer goes |
| ICMP errors and IP options that say they're longer than the packet | read past its end | shown as far as they go |
| Names of the hosts that errors come from | asked for with each error | once |
| Output to a pipe or a file | kept until its buffer is full or a packet comes | written at once |
| The bell | written past the buffer, before its line | in its place |
| `-l` with a sweep and `-c` | sends more than `-c` says, and never gets to the next size | at most `-c` |
| `-T` with `-z`, or with root's `-D` | whatever is in the variable for the packet's own header | `-T`'s |
| An output that somebody has set not to block, and that is full | what doesn't fit is lost, without a word | waits, as with any other |
| SIGINT while standard error is full | waits for its reader | ends |
| `-p ""` | crashes | "patterns must be specified as hex digits" |
| `-h 4294967296` | 0 as a step, and never ends | an invalid increment |

