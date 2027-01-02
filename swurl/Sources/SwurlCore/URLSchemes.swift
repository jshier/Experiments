internal import HTTPBytes

/// The schemes that may be used: `--proto` and `--proto-redir`.
public struct URLSchemes: Sendable {
    /// Those curl knows. All but two are refused later anyway, but can be named.
    private static let known: Set<String> = [
        "dict", "file", "ftp", "ftps", "gopher", "gophers", "http", "https", "imap", "imaps", "ldap", "ldaps", "mqtt", "mqtts", "pop3", "pop3s", "rtsp",
        "scp", "sftp", "smb", "smbs", "smtp", "smtps", "telnet", "tftp", "ws", "wss",
    ]

    public enum Failure: Error { case unknown(String), empty }

    var allowsHTTP = true, allowsHTTPS = true
    private var allowsWS = true, allowsWSS = true

    public init() {}

    static var secureOnly: Self {
        var schemes = Self()
        schemes.allowsHTTP = false
        return schemes
    }

    /// Reads curl's list: names after `+` or nothing (allowed too), `-` (not allowed) or `=` (only this, and what follows).
    ///
    /// - Parameter isForRedirects: What the list starts from is what redirects may lead to.
    public init(_ text: String, isForRedirects: Bool) throws(Failure) {
        var names: Set<String> = isForRedirects ? ["http", "https", "ftp", "ftps"] : Self.known
        for item in text.split(separator: ",") {
            let sign = item.first.flatMap { "=+-".contains($0) ? $0 : nil }, name = item.dropFirst(sign == nil ? 0 : 1).lowercased()
            let some: Set<String> = name == "all" ? Self.known : [name]
            guard name == "all" || Self.known.contains(name) else { throw .unknown(String(item.dropFirst(sign == nil ? 0 : 1))) }
            switch sign {
            case "=": names = some
            case "-": names.subtract(some)
            default: names.formUnion(some)
            }
        }
        guard !names.isEmpty else { throw .empty }
        allowsHTTP = names.contains("http")
        allowsHTTPS = names.contains("https")
        allowsWS = names.contains("ws")
        allowsWSS = names.contains("wss")
    }

    /// - Parameter isWebSocket: The URL was a `ws:` or `wss:` one.
    func allows(_ scheme: HTTPURL.Scheme, isWebSocket: Bool) -> Bool { isWebSocket ? scheme == .https ? allowsWSS : allowsWS : scheme == .https ? allowsHTTPS : allowsHTTP }

    static func name(_ scheme: HTTPURL.Scheme, isWebSocket: Bool) -> String { isWebSocket ? scheme == .https ? "wss" : "ws" : scheme == .https ? "https" : "http" }

    /// Whether `name` is a scheme curl knows.
    public static func isKnown(_ name: String) -> Bool { known.contains(name.lowercased()) }
}
