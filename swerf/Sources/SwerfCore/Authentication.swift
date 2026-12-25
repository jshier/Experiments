internal import Bytes
internal import BytesBase64
package import BytesCrypto
internal import Darwin
internal import FileBytes

/// iperf3's authorization: the user's name, password, and the time, encrypted with the server's public key, in the test's parameters.
///
/// The padding is OAEP with SHA-1, OpenSSL's, or with `--use-pkcs1-padding` PKCS #1 v1.5, which older versions have.
private func padding(_ usesPKCS1: Bool) -> RSA.EncryptionPadding { usesPKCS1 ? .pkcs1v15 : .oaep(hash: .sha1) }

/// Seconds since 1970.
private var currentTime: Int { time(nil) }

/// What a client says about itself.
package struct ClientCredentials: Sendable {
    private let userName: String
    private let password: SecretBytes
    private let key: RSA.PublicKey
    private let usesPKCS1Padding: Bool

    package init(userName: String, password: String, key: RSA.PublicKey, usesPKCS1Padding: Bool) {
        self.userName = userName
        self.password = SecretBytes(copying: password.utf8Span.span.bytes)
        self.key = key
        self.usesPKCS1Padding = usesPKCS1Padding
    }

    /// The public key in a PEM file; `nil` if there's none.
    package static func key(at path: String) -> RSA.PublicKey? {
        guard let text = try? FileIO.contents(of: [UInt8](path.utf8), limit: 1 << 20) else { return nil }
        return try? RSA.PublicKey(pemRepresentation: String(decoding: text, as: UTF8.self))
    }

    /// The token for a test that begins now.
    package func token(at time: Int? = nil) throws(TestFailure) -> String {
        var message: [UInt8] = []
        message.reserveCapacity(userName.utf8.count + password.byteCount + 64)
        defer { secureZero(&message) }
        message.append(ascii: "user: ")
        message += userName.utf8
        message.append(ascii: "\npwd:  ")
        password.withBytes { message.append(copying: $0) }
        message.append(ascii: "\nts:   ")
        message += String(time ?? currentTime).utf8
        do {
            let ciphertext = try key.encrypt(message.span.bytes, padding: padding(usesPKCS1Padding))
            return Base64.encodedString(ciphertext.span.bytes)
        } catch {
            throw TestFailure(.clientAuthentication)
        }
    }
}

/// How a server tells whom it serves.
package struct ServerAuthorization: Sendable {
    /// What came of a token.
    package enum Outcome: Equatable, Sendable {
        case accepted(user: String, time: Int)
        /// iperf3's codes: 1 for a time too far off, 2 for no file of users, 3 for a user or password that isn't in it.
        case refused(code: Int, user: String, time: Int)
        /// There's no token, or it can't be read.
        case unreadable
    }

    private let key: RSA.PrivateKey
    private let usersPath: String
    private let skewThreshold: Int
    private let usesPKCS1Padding: Bool

    /// - Parameters:
    ///   - usersPath: A file of lines, each a user's name, a comma, and the SHA-256 of `{name}password` in hexadecimal. It's read for each test.
    ///   - skewThreshold: How many seconds the client's clock may be off.
    package init(key: RSA.PrivateKey, usersPath: String, skewThreshold: Int, usesPKCS1Padding: Bool) {
        self.key = key
        self.usersPath = usersPath
        self.skewThreshold = skewThreshold
        self.usesPKCS1Padding = usesPKCS1Padding
    }

    /// The private key in a PEM file; `nil` if there's none.
    package static func key(at path: String) -> RSA.PrivateKey? {
        guard var text = try? FileIO.contents(of: [UInt8](path.utf8), limit: 1 << 20) else { return nil }
        defer { secureZero(&text) }
        return try? RSA.PrivateKey(pemRepresentation: String(decoding: text, as: UTF8.self))
    }

    package func check(_ token: String?, at time: Int? = nil) -> Outcome {
        guard let token, let ciphertext = try? Base64.decodedBytes(ignoringWhitespaceIn: token.utf8Span.span.bytes),
              let message = try? key.decrypt(ciphertext.span.bytes, padding: padding(usesPKCS1Padding))
        else { return .unreadable }
        return message.withBytes { check($0, at: time ?? currentTime) }
    }

    /// `user: NAME`, `pwd:  PASSWORD`, and `ts:   SECONDS`, a line each.
    private func check(_ message: RawSpan, at now: Int) -> Outcome {
        guard let name = Self.line(of: message, from: 0, "user: "), let password = Self.line(of: message, from: name.upperBound + 1, "pwd:  "),
              let time = Self.line(of: message, from: password.upperBound + 1, "ts:   ")
        else { return .unreadable }
        // (With PKCS #1 padding that isn't right, what was decrypted is made up: that ends here, as if it were somebody unknown.)
        guard let seconds = Int(String(decoding: [UInt8](copying: message.extracting(time)), as: UTF8.self)) else { return .unreadable }
        let user = String(decoding: [UInt8](copying: message.extracting(name)), as: UTF8.self)
        let (difference, overflows) = now.subtractingReportingOverflow(seconds)
        guard !overflows, -skewThreshold...skewThreshold ~= difference else { return .refused(code: 1, user: user, time: seconds) }

        guard let users = try? FileIO.contents(of: [UInt8](usersPath.utf8), limit: 64 << 20) else { return .refused(code: 2, user: user, time: seconds) }
        var salted: [UInt8] = []
        salted.reserveCapacity(message.byteCount)
        defer { secureZero(&salted) }
        salted.append(UInt8(ascii: "{"))
        salted.append(copying: message.extracting(name))
        salted.append(UInt8(ascii: "}"))
        salted.append(copying: message.extracting(password))
        var hash: [UInt8] = []
        hash.append(asciiHexadecimalOf: SHA256.hash(salted.span.bytes).span.bytes)
        // Every line is looked at, and hashes compared whole, whichever fits.
        var isKnown = false
        for line in users.split(whereSeparator: { $0 == 0x0A || $0 == 0x0D }) where line.first != UInt8(ascii: "#") {
            let parts = line.split(separator: UInt8(ascii: ","), maxSplits: 2)
            guard parts.count > 1, parts[1].count == hash.count else { continue }
            let isSame = zip(parts[1], hash).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
            if parts[0].elementsEqual([UInt8](copying: message.extracting(name))), isSame { isKnown = true }
        }
        return isKnown ? .accepted(user: user, time: seconds) : .refused(code: 3, user: user, time: seconds)
    }

    /// Where the rest of a line is that begins with `label`.
    private static func line(of message: RawSpan, from start: Int, _ label: StaticString) -> Range<Int>? {
        let label = [UInt8](copying: label.bytes), first = start + label.count
        guard first <= message.byteCount, (0..<label.count).allSatisfy({ message.byte(at: start + $0) == label[$0] }) else { return nil }
        var end = first
        while end < message.byteCount, message.byte(at: end) != 0x0A { end += 1 }
        return first..<end
    }
}
