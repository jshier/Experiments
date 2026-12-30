/// `--help`, which ping doesn't have: what its manual says of each option, in a line. (Mistakes are answered with ping's usage: `Arguments.usage(_:)`.)
enum Help {
    static func text(_ program: String) -> String {
        """
        Usage: \(program) [options] host
               \(program) [--help] [--version]

        Sends ICMP echo requests to a host until interrupted, and shows what comes back. The options are ping's (man ping), for IPv6 too.

        Which addresses (IPv4's, unless the host is an IPv6 address or has no other):
          -4                       only IPv4
          -6                       only IPv6; -D, -M, -P, -R, and -r aren't for it

        What's sent:
          -c count                 stop after this many packets (of each size, in a sweep)
          -s packetsize            bytes of data in a packet (default 56)
          -p pattern               up to 16 bytes, in hexadecimal, to fill packets with
          -G sweepmaxsize          send packets of growing sizes, up to this one
          -g sweepminsize          the sweep's first size (default 0)
          -h sweepincrsize         how much each of its sizes is above the last (default 1)
          -M mask | time           ask for the netmask, or for timestamps, instead of an echo
        When:
          -i wait                  seconds between packets (default 1); under 0.002 only for root
          -W waittime              milliseconds to wait for each answer
          -t timeout               end after this many seconds, whatever has come
          -o                       end with the first answer
          -l preload               send this many packets at once, then go on as usual (root)
          -f                       flood: as fast as answers come, or a hundred a second (root)
        How:
          -m ttl                   how many routers a packet may pass (IPv6's hop limit)
          -z tos                   the type of service (IPv6's traffic class), a number or a name
          -D                       set the Don't Fragment bit
          -r                       only to hosts on a network of this machine's
          -S src_addr              send from this address
          -b, -B boundif           send through this interface
          -C                       not over the cellular network
          -k traffic_class         BK_SYS, BK, BE, RD, OAM, AV, RV, VI, VO, or CTL (the default)
          -K net_service_type      BK_SYS, BK, BE, RV, AV, RD, OAM, VI, SIG, or VO
          --apple-connect          connect the socket to the host
          -d                       set SO_DEBUG on the socket
          -P policy, -R            taken, and without effect, as in ping
        To a multicast group:
          -I iface                 send from the interface with this address; for IPv6, with this name
          -T ttl                   how many routers a packet may pass
          -L                       don't send to this machine as well
        What's shown:
          -n                       addresses, without looking up names
          -q                       only the first line and the summary
          -Q                       no ICMP errors that answer these packets
          -v                       other ICMP packets too (root)
          -a                       ring the bell for each answer
          -A                       ring it when an answer is missing
          --apple-time             the time each packet came
          --apple-print-id         the ICMP identifier
          --apple-print-request    the requests too

          --help                   show this and quit
          --version                show the version and quit

        Control-T shows how it stands, Control-C ends it with a summary.
        Exit status: 0 if an answer came, 2 if none did, another number for an error.

        """
    }
}
