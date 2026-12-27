# swing

macOS' ping in Swift: the same options, output, messages, and exit codes, for IPv4 as `/sbin/ping` is. Nothing needs root that ping doesn't need it for.

```sh
swing HOST                     # a packet every second, until Control-C
swing -c 5 -i 0.2 HOST         # five of them, five a second
swing -o -t 10 HOST            # is it there? (exit code 0 with the first answer, 2 without one in ten seconds)
swing -G 1500 -g 1400 -D HOST  # sizes one after the other: which still fit?
swing --help                   # every option (ping has none, nor a --version)
```

Control-T shows how it stands. What it does otherwise than ping, and why, is in [ARCHITECTURE.md](ARCHITECTURE.md); what it costs, in [RESULTS.md](RESULTS.md).

`mise run build`, `test` (beside ping), and `bench` (the allocation and instruction gates).
