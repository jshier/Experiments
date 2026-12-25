internal import Bytes
internal import BytesCrypto
internal import HTTPBytes

/// `--aws-sigv4`: signs a request with Amazon's Signature Version 4, or another provider's of the kind (`osc`, `goog`).
struct AWSSignature {
    /// `aws` and `amz`: the algorithm's name, and the one in the headers'.
    private let provider: [UInt8], headerProvider: [UInt8]
    private let region: [UInt8], service: [UInt8]
    private let credentials: Credentials

    /// No part may be longer.
    private static let maximumPartByteCount = 64

    /// - Parameters:
    ///   - text: `provider[:provider[:region[:service]]]`; empty for Amazon's. What's missing is in the host's name, `service.region.…`.
    init(_ text: [UInt8], credentials: Credentials, host: RawSpan) throws(TransferError) {
        self.credentials = credentials
        var parts = Self.parts(text.isEmpty ? Array("aws:amz".utf8) : text, separator: UInt8(ascii: ":"), maximumCount: 4)
        guard let provider = parts.first else { throw TransferError(.badArgument, "first aws-sigv4 provider cannot be empty") }
        while parts.count < 4 { parts.append(parts.count == 1 ? provider : []) }
        self.provider = provider
        headerProvider = parts[1]
        var region = parts[2], service = parts[3]
        if service.isEmpty {
            // (A part counts only with a dot after it.)
            let labels = [UInt8](copying: host).split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
            func label(_ index: Int) -> [UInt8]? {
                guard labels.count > index + 1, !labels[index].isEmpty, labels[index].count <= Self.maximumPartByteCount else { return nil }
                return Array(labels[index])
            }
            guard let first = label(0) else { throw TransferError(.malformedURL, "aws-sigv4: service missing in parameters and hostname") }
            service = first
            if region.isEmpty {
                guard let second = label(1) else { throw TransferError(.malformedURL, "aws-sigv4: region missing in parameters and hostname") }
                region = second
            }
        }
        self.region = region
        self.service = service
    }

    /// The parts up to the first that's empty or too long.
    private static func parts(_ text: [UInt8], separator: UInt8, maximumCount: Int) -> [[UInt8]] {
        var result: [[UInt8]] = []
        for part in text.split(separator: separator, omittingEmptySubsequences: false).prefix(maximumCount) {
            guard !part.isEmpty, part.count <= maximumPartByteCount else { break }
            result.append(Array(part))
        }
        return result
    }

    /// The request, as far as it's signed.
    struct Subject {
        var method: [UInt8], path: [UInt8], query: [UInt8]
        /// The `Host` that's sent unless the user's own is, its name included; empty for none.
        var hostLine: [UInt8]
        var headers: [CustomHeader]
        /// What's sent if it's in memory (`-d`), or else empty.
        var payload: [UInt8]
        /// There's a body that isn't ``payload``.
        var hasOtherBody: Bool
    }

    /// The lines to add to the request's head: `Authorization`, and the date and the payload's hash if they're needed.
    ///
    /// - Parameter time: Now, in seconds since 1970.
    func fields(for subject: Subject, time: Int) -> [UInt8] {
        let prefix = "x-" + Self.text(headerProvider).lowercased(), hashName = "\(prefix)-content-sha256"
        var payloadHash: [UInt8], hashLine: [UInt8] = []
        if let given = Self.value(of: hashName, in: subject.headers) {
            payloadHash = given
        } else {
            payloadHash = Self.hash(subject.payload)
            // S3 wants to be told, and takes a request whose body nobody has looked at.
            if Self.text(provider).lowercased() == "aws", Self.text(service).lowercased() == "s3" {
                if subject.hasOtherBody { payloadHash = Array("UNSIGNED-PAYLOAD".utf8) }
                hashLine = Array("\(hashName): ".utf8) + payloadHash
            }
        }
        var timestamp = UTCTime(time).compact, dateLine: [UInt8] = []
        if let given = Self.value(of: "\(prefix)-date", in: subject.headers) ?? Self.value(of: "date", in: subject.headers) {
            timestamp = Array(given.prefix { $0.isASCIILetter || $0.isASCIIDigit })
            if timestamp.count != 16 { timestamp = [] }
        } else {
            let name = Self.text(headerProvider).lowercased()
            dateLine = Array("X-\(name.prefix(1).uppercased())\(name.dropFirst())-Date: ".utf8) + timestamp
        }

        // The canonical request.
        var signed: [(name: [UInt8], value: [UInt8])] = []
        func sign(_ line: [UInt8]) {
            guard let colon = line.firstIndex(of: UInt8(ascii: ":")) else { return }
            signed.append((Self.lowercased(line[..<colon]), Self.collapsed(line[(colon + 1)...])))
        }
        if !subject.hostLine.isEmpty { sign(subject.hostLine) }
        if !hashLine.isEmpty { sign(hashLine) }
        for header in subject.headers where header.kind != .removal {
            var line: [UInt8] = []
            header.append(to: &line)
            sign(line.dropLast(2))
        }
        if !dateLine.isEmpty { sign(dateLine) }
        // (Those of one name stay in order, and become one.)
        let order = signed.indices.sorted { signed[$0].name == signed[$1].name ? $0 < $1 : signed[$0].name.lexicographicallyPrecedes(signed[$1].name) }
        var canonicalHeaders: [UInt8] = [], signedNames: [UInt8] = [], last: [UInt8]?
        for index in order {
            let (name, value) = signed[index]
            if name == last {
                canonicalHeaders += [UInt8(ascii: ",")] + value
                continue
            }
            if last != nil {
                canonicalHeaders.append(0x0A)
                signedNames.append(UInt8(ascii: ";"))
            }
            canonicalHeaders += name + [UInt8(ascii: ":")] + value
            signedNames += name
            last = name
        }
        canonicalHeaders.append(0x0A)
        let request = [subject.method, canonicalPath(subject.path), Self.canonicalQuery(subject.query), canonicalHeaders, signedNames, payloadHash]
            .joined(separator: [0x0A])

        // What's signed, and the key: today's, for the region and the service.
        let date = Array(timestamp.prefix(8)), kind = Self.lowercased(provider[...]) + Array("4_request".utf8)
        let algorithm = Array(Self.text(provider).uppercased().utf8) + Array("4".utf8)
        let scope = [date, region, service, kind].joined(separator: [UInt8(ascii: "/")])
        let subject = [algorithm + Array("-HMAC-SHA256".utf8), timestamp, Array(scope), Self.hash(Array(request))].joined(separator: [0x0A])
        // (Each key as good as the first, for a day at least, but the last, which is the signature.)
        var key: [UInt8] = []
        key.reserveCapacity(algorithm.count &+ credentials.password.byteCount)
        key += algorithm
        credentials.password.withBytes { key.append(copying: $0) }
        for part in [date, region, service, kind, Array(subject)] {
            let next = Self.code(part, key: key)
            secureZero(&key)
            key = next
        }

        var result = Array("Authorization: ".utf8) + algorithm + Array("-HMAC-SHA256 Credential=".utf8)
        HTTPPercentEncoding.append(credentials.user.span.bytes, to: &result)
        result += Array("/".utf8) + scope + Array(", SignedHeaders=".utf8) + signedNames + Array(", Signature=".utf8)
        result.append(contentsOf: String(hexadecimal: key.span.bytes).utf8)
        for line in [dateLine, hashLine] where !line.isEmpty { result += Array("\r\n".utf8) + line }
        return result + Array("\r\n".utf8)
    }

    // MARK: Canonical forms

    /// The path, percent-encoded once more, but S3's as it is.
    private func canonicalPath(_ path: [UInt8]) -> [UInt8] {
        let isEncodedAgain = !["s3", "s3express", "s3-outposts", "s3-object-lambda"].contains(Self.text(service))
        guard !path.isEmpty else { return [UInt8(ascii: "/")] }
        let bytes = path.span.bytes, kept = HTTPPercentEncoding.ByteSet.unreserved.union(.init("/"))
        var result: [UInt8] = [], start = 0, index = 0
        while !isEncodedAgain, index < path.count {
            guard HTTPPercentEncoding.hasEscape(bytes, at: index) else {
                index += 1
                continue
            }
            HTTPPercentEncoding.append(bytes.extracting(start..<index), keeping: kept, to: &result)
            result += path[index..<index + 3]
            index += 3
            start = index
        }
        HTTPPercentEncoding.append(bytes.extracting(droppingFirst: start), keeping: kept, to: &result)
        return result
    }

    /// The parameters in order, each encoded one way.
    private static func canonicalQuery(_ query: [UInt8]) -> [UInt8] {
        var pairs: [(name: [UInt8], value: [UInt8])] = []
        for part in query.split(separator: UInt8(ascii: "&")) {
            let halves = part.split(separator: UInt8(ascii: "="), maxSplits: 1, omittingEmptySubsequences: false)
            pairs.append((normalized(halves[0]), halves.count > 1 ? normalized(halves[1]) : []))
        }
        pairs.sort { $0.name == $1.name ? $0.value.lexicographicallyPrecedes($1.value) : $0.name.lexicographicallyPrecedes($1.name) }
        return Array(pairs.map { $0.name + [UInt8(ascii: "=")] + $0.value }.joined(separator: [UInt8(ascii: "&")]))
    }

    /// Decoded and encoded again; a `+` is a blank, but not one that was encoded.
    private static func normalized(_ text: ArraySlice<UInt8>) -> [UInt8] {
        let blanked = text.map { $0 == UInt8(ascii: "+") ? 0x20 : $0 }
        var result: [UInt8] = []
        HTTPPercentEncoding.append(HTTPPercentEncoding.decodedLeniently(blanked.span.bytes).span.bytes, to: &result)
        return result
    }

    // MARK: Pieces

    /// Without blanks around it, and one where there were several.
    private static func collapsed(_ value: ArraySlice<UInt8>) -> [UInt8] {
        Array(value.split(whereSeparator: \.isASCIIBlank).joined(separator: [0x20]))
    }

    private static func lowercased(_ text: ArraySlice<UInt8>) -> [UInt8] { text.map(\.asciiLowercased) }
    private static func text(_ bytes: some Collection<UInt8>) -> String { String(decoding: bytes, as: UTF8.self) }

    /// The value of the first of the user's headers of that name.
    private static func value(of name: String, in headers: [CustomHeader]) -> [UInt8]? {
        for header in headers where header.kind != .removal && !header.hasBlankBeforeColon && lowercased(header.line[..<header.nameByteCount]).elementsEqual(name.utf8) {
            guard header.kind != .empty else { return [] }
            return [UInt8](copying: header.line.span.bytes.extracting(droppingFirst: header.nameByteCount + 1).trimmingASCIIBlanks())
        }
        return nil
    }

    /// SHA-256, in hexadecimal.
    private static func hash(_ bytes: [UInt8]) -> [UInt8] {
        let digest = SHA256.hash(bytes.span.bytes)
        return Array(String(hexadecimal: digest.span.bytes).utf8)
    }

    private static func code(_ message: [UInt8], key: [UInt8]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 32)
        var room = output.mutableSpan, span = room.mutableBytes
        HMAC<SHA256>.authenticationCode(for: message.span.bytes, key: key.span.bytes, into: &span)
        return output
    }
}
