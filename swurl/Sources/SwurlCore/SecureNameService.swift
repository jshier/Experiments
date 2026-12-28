internal import Bytes
internal import BytesSockets
internal import Darwin
public import HTTPBytes

/// `--doh-url`: names looked up by asking a server over HTTPS (RFC 8484) in place of the system.
public struct NameServiceOptions: Sendable {
    /// The server, an `https` URL. Its own name is the system's to look up, or `--resolve`'s.
    public var url: HTTPURL
    /// `--doh-insecure`: `false` to take any certificate. The transfer's own `-k` says nothing of this server.
    public var verifies = true
    /// `--doh-cert-status`: it must send word from its certificate's issuer. The transfer's own `--cert-status` says nothing of this server, either.
    public var asksStatus = false

    public init(url: HTTPURL) { self.url = url }
}

/// A command's: it keeps the connection to the server, and what it said for a minute (as curl does).
final class SecureNameService {
    private let client = Client()
    /// What ends a question from another thread, while one is asked.
    var abort: HandshakeAbort? {
        get { client.abort }
        set { client.abort = newValue }
    }

    private var known: [(host: [UInt8], family: Int32, addresses: [[UInt8]], until: UInt64)] = []
    private static let lifetime: UInt64 = 60_000_000_000
    private static let maximumKnownCount = 1000

    /// - Parameter options: The transfer's.
    func addresses(of host: [UInt8], port: UInt16, _ service: NameServiceOptions, _ options: TransferOptions, deadline: Deadline) throws(Resolver.Failure) -> [SocketAddress] {
        var found: [[UInt8]] = []
        // IPv6 first, as the system has them.
        for (family, type) in [(AF_INET6, DNSMessage.RecordType.aaaa), (AF_INET, .a)] {
            switch options.connection.family {
            case .v4 where family == AF_INET6, .v6 where family == AF_INET: continue
            default: break
            }
            known.removeAll { $0.until <= now() }
            if let entry = known.first(where: { $0.family == family && $0.host.span.bytes.equalsIgnoringASCIICase(host.span.bytes) }) {
                found += entry.addresses
                continue
            }
            let addresses = try ask(host, type, service, options, deadline: deadline)
            if known.count == Self.maximumKnownCount { known.removeFirst() }
            known.append((host, family, addresses, now() &+ Self.lifetime))
            found += addresses
        }
        guard !found.isEmpty else { throw .notFound }
        return found.compactMap { SocketAddress(bytes: $0, port: port) }
    }

    /// The addresses in the server's answer; none if there isn't a good one. (The other family may still have some.)
    private func ask(
        _ host: [UInt8], _ type: DNSMessage.RecordType, _ service: NameServiceOptions, _ options: TransferOptions, deadline: Deadline
    ) throws(Resolver.Failure) -> [[UInt8]] {
        guard let query = DNSMessage.query(host, type) else { return [] }
        var request = TransferOptions()
        request.request.kind = .post
        request.request.body = .bytes(query)
        request.request.contentType = "application/dns-message"
        request.schemes = .secureOnly
        request.connection = options.connection
        request.connection.nameService = nil
        request.connection.announcement = nil
        request.connection.routes = []
        request.connection.unixSocketPath = []
        if !deadline.isNone { request.connection.transferTimeout = Swift.max(deadline.time &- Swift.min(now(), deadline.time), 1) }
        request.tls.offersHTTP2 = true
        request.tls.verifies = service.verifies
        request.tls.asksStatus = service.asksStatus
        request.tls.rootFiles = options.tls.rootFiles
        request.tls.rootDirectories = options.tls.rootDirectories
        request.tls.asksSystem = options.tls.asksSystem
        request.tls.revocationFile = options.tls.revocationFile
        request.maximumBodyByteCount = DNSMessage.maximumByteCount
        var answer = Answer(), info = TransferInfo()
        do { try client.perform(service.url, request, handler: &answer, info: &info) } catch {
            if !deadline.isNone, now() >= deadline.time { throw .timedOut }
            return []
        }
        return info.status == 200 ? DNSMessage.addresses(type, in: answer.bytes) : []
    }

    private struct Answer: ~Copyable, ResponseHandler, TransferObserver {
        var bytes: [UInt8] = []
        mutating func receiveField(_: HTTPFieldView) {}
        mutating func receiveHead(_: ResponseHead, bytes _: RawSpan) throws(TransferError) -> BodyDisposition { .deliver }
        mutating func receiveBody(_ body: RawSpan) throws(TransferError) {
            // (A coded body's announced size says little of what it becomes.)
            guard bytes.count + body.byteCount <= DNSMessage.maximumByteCount else { throw TransferError(.writeError, "A DNS message of more than 64 KB") }
            bytes.append(copying: body)
        }

        mutating func receiveTrailer(_: HTTPFieldView) throws(TransferError) {}
        mutating func flush() throws(TransferError) {}
    }
}

/// As much of DNS's messages (RFC 1035) as asking for a name's addresses takes.
package enum DNSMessage {
    package enum RecordType: UInt16, Sendable { case a = 1, aaaa = 28 }

    static let maximumByteCount = 1 << 16

    /// The question; `nil` if `host` can't be a name in DNS.
    package static func query(_ host: [UInt8], _ type: RecordType) -> [UInt8]? {
        // No number of its own (a cache may answer), "recursion desired", one question.
        var message: [UInt8] = [0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]
        var labels = host.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        if labels.count > 1, labels.last?.isEmpty ?? false { labels.removeLast() }
        for label in labels {
            guard 1...63 ~= label.count else { return nil }
            message.append(sectionPrefixedBy: UInt8.self) { $0 += label }
        }
        message.append(0)
        guard message.count - 12 <= 255 else { return nil }
        message += [0, UInt8(type.rawValue), 0, 1]
        return message
    }

    /// The addresses of that type in an answer, whichever names they're for: a server follows the aliases itself. None of one that's cut
    /// short or says there's an error.
    package static func addresses(_ type: RecordType, in message: [UInt8]) -> [[UInt8]] {
        guard message.count >= 12, message[2] & 0x80 != 0, message[3] & 0x0F == 0 else { return [] }
        func number(_ offset: Int) -> Int { Int(message[offset]) << 8 | Int(message[offset + 1]) }
        var position = 12, found: [[UInt8]] = []
        /// Passes over a name: labels, and a zero or a pointer to the rest.
        func skipName() -> Bool {
            while position < message.count {
                let length = Int(message[position])
                if length >= 0xC0 { position += 1 }
                position += 1
                if length == 0 || length >= 0xC0 { return position <= message.count }
                guard length < 64 else { return false }
                position += length
            }
            return false
        }
        for _ in 0..<number(4) {
            guard skipName(), position + 4 <= message.count else { return [] }
            position += 4
        }
        for _ in 0..<number(6) {
            guard skipName(), position + 10 <= message.count else { return [] }
            let record = number(position), `class` = number(position + 2), byteCount = number(position + 8)
            position += 10
            guard position + byteCount <= message.count else { return [] }
            if record == Int(type.rawValue), `class` == 1, byteCount == (type == .a ? 4 : 16) { found.append(Array(message[position..<position + byteCount])) }
            position += byteCount
        }
        return found
    }
}
