internal import Bytes
internal import BytesCrypto
internal import HTTPBytes

/// Ways to say who's asking.
public struct AuthenticationSchemes: OptionSet, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let basic = Self(rawValue: 1), digest = Self(rawValue: 2), bearer = Self(rawValue: 4)
    /// `--anyauth`: the best of what the server offers, which a first request without credentials asks.
    public static let any: Self = [.basic, .digest, .bearer]
    /// None of them would do.
    fileprivate static let unusable = Self(rawValue: 128)
}

/// Who's asking, for a transfer's requests: the server's challenges and the proxy's, and the answers to them (RFC 9110 §11).
///
/// The course is curl's. One scheme alone is used at once: Basic and a token are sent with the first request; Digest, which needs the server's
/// nonce first, sends a request without credentials (and without its body, if it has one), then the request again. Several are chosen from once the
/// server has said what it takes.
///
/// A class: the request's writer and the response's reader share it. It's one transfer's, which one thread at a time works on (hence `@unchecked`).
final class Authentication: @unchecked Sendable {
    /// One end that may want to know: the server, or the proxy.
    struct Party {
        var credentials: Credentials?
        var bearer: [UInt8] = []
        var wanted = AuthenticationSchemes.basic
        /// The user's own header takes this one's place.
        var isOverridden = false
        /// What's used: ``wanted`` until the other end has said what it takes.
        private(set) var picked: AuthenticationSchemes = []
        private var offered: AuthenticationSchemes = []
        private(set) var digest = DigestChallenge()
        /// There's nothing more to find out.
        var isDone = false
        /// The value of the field for the request being made, or empty.
        private(set) var value: [UInt8] = []
        /// This response has had a Digest challenge.
        private var hasReadDigest = false

        /// Makes the request's field.
        ///
        /// - Returns: Whether the other end is still to be asked for its nonce.
        mutating func prepare(method: RawSpan, target: RawSpan) -> Bool {
            value.removeAll(keepingCapacity: true)
            hasReadDigest = false
            guard credentials != nil || !bearer.isEmpty else {
                isDone = true
                return false
            }
            if picked.isEmpty { picked = wanted }
            switch picked {
            case .digest:
                guard let credentials else { return false }
                isDone = !digest.nonce.isEmpty
                if isDone { digest.writeAnswer(credentials, method: method, target: target, to: &value) }
                return !isDone
            case .basic:
                if let credentials, !isOverridden { value = basicAuthorization(user: credentials.user, password: credentials.password) }
                isDone = true
            case .bearer:
                if !isOverridden, !bearer.isEmpty { value = [UInt8]("Bearer ".utf8) + bearer }
                isDone = true
            default: break
            }
            return false
        }

        /// Reads a challenge's field.
        ///
        /// - Returns: `false` if it says that what was sent isn't right, or makes no sense.
        mutating func receive(_ field: RawSpan) -> Bool {
            var isFine = true, position = 0
            while position < field.byteCount {
                let rest = field.extracting(droppingFirst: position)
                if Self.isScheme("Digest", rest) {
                    // (The first that's offered.)
                    if !hasReadDigest {
                        hasReadDigest = true
                        switch digest.receive(rest.extracting(droppingFirst: 6)) {
                        case .usable: offered.insert(.digest)
                        case .unusable:
                            offered.insert(.digest)
                            isFine = false
                        }
                    }
                } else if Self.isScheme("Basic", rest) || Self.isScheme("Bearer", rest) {
                    let scheme = Self.isScheme("Basic", rest) ? AuthenticationSchemes.basic : .bearer
                    offered.insert(scheme)
                    if picked == scheme {
                        offered = []
                        isFine = false
                    }
                }
                position = Self.nextElement(field, after: position)
            }
            return isFine
        }

        private static func isScheme(_ name: StaticString, _ text: RawSpan) -> Bool {
            let count = name.utf8CodeUnitCount
            guard text.byteCount >= count, HTTPToken.equalsIgnoringCase(text.extracting(first: count), name.bytes) else { return false }
            guard text.byteCount > count else { return true }
            let next = text.byte(at: count)
            return (next | 0x20) &- 0x61 >= 26 && next &- 0x30 >= 10
        }

        /// After the next comma that isn't in quotes, and the blanks that follow it.
        private static func nextElement(_ field: RawSpan, after start: Int) -> Int {
            var position = start, isQuoted = false
            while position < field.byteCount {
                switch field.byte(at: position) {
                case UInt8(ascii: "\\") where isQuoted: position += 1
                case UInt8(ascii: "\""): isQuoted.toggle()
                case UInt8(ascii: ",") where !isQuoted:
                    position += 1
                    while position < field.byteCount, field.byte(at: position) == 0x20 || field.byte(at: position) == 0x09 { position += 1 }
                    return position
                default: break
                }
                position += 1
            }
            return position
        }

        /// Chooses the best of what's offered.
        ///
        /// - Returns: Whether there's one.
        mutating func pick() -> Bool {
            let usable = offered.intersection(wanted)
            offered = []
            hasReadDigest = false
            if usable.contains(.bearer), !bearer.isEmpty { picked = .bearer
            } else if usable.contains(.digest), credentials != nil { picked = .digest
            } else if usable.contains(.basic), credentials != nil { picked = .basic
            } else {
                picked = .unusable
                return false
            }
            return true
        }

        /// Another server's hop: its own credentials, and nothing of the last one's challenge.
        mutating func change(credentials: Credentials?, bearer: [UInt8], isSameOrigin: Bool) {
            if !isSameOrigin || self.credentials != credentials { digest = DigestChallenge() }
            self.credentials = credentials
            self.bearer = bearer
        }

        var isEmpty: Bool { credentials == nil && bearer.isEmpty }
    }

    var server = Party(), proxy = Party()
    /// What was sent wasn't right: nothing is tried again.
    private(set) var hasProblem = false
    /// The request goes without its body: its answer is the challenge.
    private(set) var isProbe = false
    /// The response's request is to be made again, with what it said.
    private(set) var asksAgain = false

    /// Makes the fields for a request.
    ///
    /// - Parameters:
    ///   - reachesProxy: Whether the proxy itself is asked, rather than a server through it.
    ///   - hasBody: Whether the request is of a kind that has one.
    func prepare(method: RawSpan, target: RawSpan, reachesProxy: Bool, hasBody: Bool) {
        asksAgain = false
        var isWaiting = false
        if reachesProxy { isWaiting = proxy.prepare(method: method, target: target) } else { proxy.isDone = true }
        if server.prepare(method: method, target: target) { isWaiting = true }
        isProbe = isWaiting && hasBody
    }

    /// Makes the proxy's field for a `CONNECT`.
    func prepareTunnel(to authority: RawSpan) {
        asksAgain = false
        isProbe = false
        _ = proxy.prepare(method: ("CONNECT" as StaticString).bytes, target: authority)
    }

    func receiveChallenge(_ field: RawSpan, isProxy: Bool) {
        let isFine = isProxy ? proxy.receive(field) : server.receive(field)
        if !isFine { hasProblem = true }
    }

    /// Decides, at a response's head, whether its request is made again.
    ///
    /// - Parameter isTunnel: It's a proxy's to a `CONNECT`: what the server wants isn't its to say.
    func judge(status: Int, hasBody: Bool, isTunnel: Bool = false) -> Bool {
        guard !hasProblem else { return false }
        let isAccepted = isProbe && status < 300
        var hasPicked = false
        if !server.isEmpty, !isTunnel, status == 401 || isAccepted {
            if server.pick() { hasPicked = true } else { hasProblem = true }
        }
        if !proxy.isEmpty, status == 407 || isAccepted {
            if proxy.pick() { hasPicked = true } else { hasProblem = true }
        }
        if hasPicked {
            asksAgain = true
        } else if isAccepted, !server.isDone, hasBody {
            // Nobody asks who it is: once more, with the body.
            server.isDone = true
            asksAgain = true
        }
        return asksAgain
    }
}

/// A Digest challenge, and the answers to it (RFC 7616).
struct DigestChallenge {
    enum Reading { case usable, unusable }

    private enum Algorithm { case md5, sha256, sha512_256 }

    private(set) var nonce: [UInt8] = []
    private var realm: [UInt8] = [], opaque: [UInt8] = []
    /// As the server spelled it, or empty: MD5 then.
    private var algorithmName: [UInt8] = []
    private var algorithm = Algorithm.md5
    /// `-sess`: the key is made with the nonces.
    private var isSession = false
    /// `auth`, `auth-int`, or empty.
    private var protection: [UInt8] = []
    private var hidesUser = false
    private var hasOpaque = false
    /// The client's own nonce, and how many requests the server's has been used for.
    private var clientNonce: [UInt8] = [], useCount = 0

    /// Reads the parameters of a challenge. (Not `HTTPChallenges`, which takes only what the grammar allows: values with characters that need quotes
    /// and don't have them are common.)
    mutating func receive(_ parameters: RawSpan) -> Reading {
        let hadNonce = !nonce.isEmpty
        var isStale = false, position = 0
        self = Self()
        while let (name, value) = Self.parameter(in: parameters, &position) {
            switch String(decoding: name, as: UTF8.self).lowercased() {
            case "nonce": nonce = value
            case "stale": if Self.equals(value, "true") { isStale = true }
            case "realm": realm = value
            case "opaque":
                opaque = value
                hasOpaque = true
            case "qop":
                var hasAuth = false, hasAuthInt = false
                HTTPList.forEachElement(of: value.span.bytes) {
                    if HTTPToken.equalsIgnoringCase($0, "auth") { hasAuth = true }
                    if HTTPToken.equalsIgnoringCase($0, "auth-int") { hasAuthInt = true }
                }
                if hasAuth { protection = [UInt8]("auth".utf8) } else if hasAuthInt { protection = [UInt8]("auth-int".utf8) }
            case "algorithm":
                algorithmName = value
                switch String(decoding: value, as: UTF8.self).lowercased() {
                case "md5": (algorithm, isSession) = (.md5, false)
                case "md5-sess": (algorithm, isSession) = (.md5, true)
                case "sha-256": (algorithm, isSession) = (.sha256, false)
                case "sha-256-sess": (algorithm, isSession) = (.sha256, true)
                case "sha-512-256": (algorithm, isSession) = (.sha512_256, false)
                case "sha-512-256-sess": (algorithm, isSession) = (.sha512_256, true)
                default: return .unusable
                }
            case "userhash": if Self.equals(value, "true") { hidesUser = true }
            default: break
            }
        }
        // Another nonce, and not because the last was old: the answer was wrong.
        if hadNonce, !isStale { return .unusable }
        return nonce.isEmpty || isSession && protection.isEmpty ? .unusable : .usable
    }

    private static func equals(_ value: [UInt8], _ text: StaticString) -> Bool { HTTPToken.equalsIgnoringCase(value.span.bytes, text.bytes) }

    /// The next `name=value`, the value with or without quotes; `nil` at the end, or at what isn't one.
    private static func parameter(in text: RawSpan, _ position: inout Int) -> (name: [UInt8], value: [UInt8])? {
        while position < text.byteCount, text.byte(at: position) == 0x20 || text.byte(at: position) == 0x09 || text.byte(at: position) == UInt8(ascii: ",") { position += 1 }
        let start = position
        while position < text.byteCount, text.byte(at: position) != UInt8(ascii: "=") { position += 1 }
        guard position < text.byteCount, position > start else { return nil }
        let name = [UInt8](copying: text.extracting(start..<position))
        position += 1
        var value: [UInt8] = []
        guard position < text.byteCount, text.byte(at: position) == UInt8(ascii: "\"") else {
            while position < text.byteCount, text.byte(at: position) != UInt8(ascii: ",") {
                value.append(text.byte(at: position))
                position += 1
            }
            while value.last == 0x20 || value.last == 0x09 { value.removeLast() }
            return (name, value)
        }
        position += 1
        while position < text.byteCount {
            var byte = text.byte(at: position)
            position += 1
            if byte == UInt8(ascii: "\"") { return (name, value) }
            if byte == UInt8(ascii: "\\") {
                guard position < text.byteCount else { return nil }
                byte = text.byte(at: position)
                position += 1
            }
            value.append(byte)
        }
        // (Quotes that don't close, do at the end.)
        return (name, value)
    }

    /// Writes the value of `Authorization` for a request.
    mutating func writeAnswer(_ credentials: Credentials, method: RawSpan, target: RawSpan, to output: inout [UInt8]) {
        if clientNonce.isEmpty { clientNonce.append(randomLettersAndDigits: 16) }
        useCount += 1
        let colon = [UInt8(ascii: ":")], target = [UInt8](copying: target), hasProtection = !protection.isEmpty
        var count: [UInt8] = []
        let digits = String(useCount, radix: 16).utf8
        count.append(contentsOf: repeatElement(UInt8(ascii: "0"), count: Swift.max(8 - digits.count, 0)))
        count.append(contentsOf: digits)

        var key = hash(credentials.user + colon + realm + colon + credentials.password)
        if isSession { key = hash(key + colon + nonce + colon + clientNonce) }
        var request = [UInt8](copying: method) + colon + target
        // (The body's hash would be of all of it, before any is sent: as curl, an empty one's.)
        if protection.count > 4 { request += colon + hash([]) }
        var proof = key + colon + nonce + colon
        if hasProtection { proof += count + colon + clientNonce + colon + protection + colon }
        proof += hash(request)

        output.append(text: "Digest username=\"")
        Self.appendQuoted(hidesUser ? hash(credentials.user + colon + realm) : credentials.user, to: &output)
        output.append(text: "\", realm=\"")
        Self.appendQuoted(realm, to: &output)
        output.append(text: "\", nonce=\"")
        Self.appendQuoted(nonce, to: &output)
        output.append(text: "\", uri=\"")
        Self.appendQuoted(target, to: &output)
        if hasProtection {
            output.append(text: "\", cnonce=\"")
            output += clientNonce
            output.append(text: "\", nc=")
            output += count
            output.append(text: ", qop=")
            output += protection
            output.append(text: ", response=\"")
        } else {
            output.append(text: "\", response=\"")
        }
        output += hash(proof)
        output.append(text: "\"")
        if hasOpaque {
            output.append(text: ", opaque=\"")
            Self.appendQuoted(opaque, to: &output)
            output.append(text: "\"")
        }
        if !algorithmName.isEmpty {
            output.append(text: ", algorithm=")
            output += algorithmName
        }
        if hidesUser { output.append(text: ", userhash=true") }
    }

    /// `bytes`' hash in hexadecimal.
    private func hash(_ bytes: [UInt8]) -> [UInt8] {
        switch algorithm {
        case .md5:
            let digest = MD5.hash(bytes.span.bytes)
            return Self.hexadecimal(digest.span.bytes)
        case .sha256:
            let digest = SHA256.hash(bytes.span.bytes)
            return Self.hexadecimal(digest.span.bytes)
        case .sha512_256:
            let digest = SHA512_256.hash(bytes.span.bytes)
            return Self.hexadecimal(digest.span.bytes)
        }
    }

    private static func hexadecimal(_ bytes: RawSpan) -> [UInt8] {
        var text: [UInt8] = []
        text.reserveCapacity(bytes.byteCount * 2)
        for offset in 0..<bytes.byteCount {
            let byte = bytes.byte(at: offset)
            for digit in [byte >> 4, byte & 15] { text.append(digit < 10 ? 0x30 &+ digit : 0x57 &+ digit) }
        }
        return text
    }

    /// What goes between quotes: quotes and backslashes with a backslash, and controls, which no field may have, as `%XX`.
    private static func appendQuoted(_ text: [UInt8], to output: inout [UInt8]) {
        for byte in text {
            if byte < 0x20 || byte == 0x7F {
                output.append(UInt8(ascii: "%"))
                for digit in [byte >> 4, byte & 15] { output.append(digit < 10 ? 0x30 &+ digit : 0x37 &+ digit) }
                continue
            }
            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") { output.append(UInt8(ascii: "\\")) }
            output.append(byte)
        }
    }
}
