internal import Bytes
public import HTTPBytes

/// An HTTP proxy (`-x`, `http_proxy`).
public struct ProxyOptions: Sendable {
    public var url: HTTPURL
    /// The value after `Proxy-Authorization: `, or empty.
    public var authorization: [UInt8]

    public init(url: HTTPURL, authorization: [UInt8] = []) {
        self.url = url
        self.authorization = authorization
    }
}

/// Which proxy a URL goes through. Asked for every hop: a redirect can lead to a host that's reached directly, or from one.
public struct ProxySettings: Sendable {
    /// For `http` URLs, and for `https` ones.
    public var plain: ProxyOptions?, secure: ProxyOptions?
    /// `no_proxy`'s entries, separated by commas or spaces: names (and everything under them), addresses, `address/bits`, or `*`.
    public var bypassed: [UInt8] = []

    public init() {}

    func proxy(for url: borrowing HTTPURL) -> ProxyOptions? {
        guard let proxy = url.scheme == .https ? secure : plain else { return nil }
        return bypasses([UInt8](copying: url.host)) ? nil : proxy
    }

    private func bypasses(_ host: [UInt8]) -> Bool {
        for entry in bypassed.split(whereSeparator: { $0 == UInt8(ascii: ",") || $0 == 0x20 || $0 == 0x09 }) {
            var name = Array(entry)
            if name == [UInt8(ascii: "*")] { return true }
            if let matches = Self.block(name, contains: host) {
                if matches { return true }
                continue
            }
            if name.first == UInt8(ascii: ".") { name.removeFirst() }
            if name.first == UInt8(ascii: "["), name.last == UInt8(ascii: "]") { name = Array(name.dropFirst().dropLast()) }
            guard !name.isEmpty, name.count <= host.count,
                  HTTPToken.equalsIgnoringCase(host.span.bytes.extracting(droppingFirst: host.count - name.count), name.span.bytes) else { continue }
            if name.count == host.count || host[host.count - name.count - 1] == UInt8(ascii: ".") { return true }
        }
        return false
    }

    /// Whether `host` is in the block `text` writes as `address/bits`; `nil` if `text` isn't one.
    private static func block(_ text: [UInt8], contains host: [UInt8]) -> Bool? {
        guard let slash = text.lastIndex(of: UInt8(ascii: "/")), let bits = HTTPToken.decimal(text.span.bytes.extracting(droppingFirst: slash + 1)) else { return nil }
        var network = Array(text[..<slash])
        if network.first == UInt8(ascii: "["), network.last == UInt8(ascii: "]") { network = Array(network.dropFirst().dropLast()) }
        if let block = HTTPHost.ipv4Address(network.span.bytes) {
            guard bits <= 32, let address = HTTPHost.ipv4Address(host.span.bytes) else { return false }
            return bits == 0 || (block ^ address) >> UInt32(32 - bits) == 0
        }
        if let block = HTTPHost.ipv6Address(network.span.bytes) {
            guard bits <= 128, let address = HTTPHost.ipv6Address(host.span.bytes) else { return false }
            for group in 0..<8 {
                let wanted = Swift.min(Swift.max(bits - group * 16, 0), 16)
                guard wanted == 0 || (block[group] ^ address[group]) >> UInt16(16 - wanted) == 0 else { return false }
            }
            return true
        }
        return nil
    }
}
