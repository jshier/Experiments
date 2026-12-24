import Bytes

public extension HTTPHost {
    /// `host` without the brackets around it, if it has both: an IPv6 address as a URL or a command line writes it. (`[]`
    /// becomes empty.)
    @_lifetime(copy host)
    static func withoutBrackets(_ host: RawSpan) -> RawSpan {
        let count = host.byteCount
        guard count >= 2, host.byte(at: 0) == 0x5B, host.byte(at: count &- 1) == 0x5D else { return host }
        return host.extracting(1..<count &- 1)
    }

    /// `host` without the dot at its end, if it has one: the same name (RFC 1034 §3.1), which cookies, HSTS, and `Alt-Svc`
    /// keep without it. (`.` becomes empty; of several dots, one goes.)
    @_lifetime(copy host)
    static func withoutTrailingDot(_ host: RawSpan) -> RawSpan {
        let count = host.byteCount
        guard count > 0, host.byte(at: count &- 1) == 0x2E else { return host }
        return host.extracting(0..<count &- 1)
    }
}
