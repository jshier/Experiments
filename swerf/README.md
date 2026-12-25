# swerf

iperf3 in Swift: measures what a network carries, between a client and a server. It speaks iperf3's protocol, so either end can be iperf3 (3.x), and takes its options.

```sh
swerf -s                       # a server, on port 5201
swerf -c HOST                  # ten seconds of TCP to it
swerf -c HOST -R -P 4 -t 5     # from it, over four connections, for five seconds
swerf -c HOST -u -b 1G         # UDP at 1 Gbit/s
swerf -c HOST -J               # as JSON
swerf --help
```

What it does otherwise than iperf3, and why, is in [ARCHITECTURE.md](ARCHITECTURE.md); how fast it is, in [RESULTS.md](RESULTS.md).

`mise run build`, `test`, `compare` (against iperf3, over loopback), and `bench` (the allocation gates).
