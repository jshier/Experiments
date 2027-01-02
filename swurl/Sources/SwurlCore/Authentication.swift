internal import Bytes
internal import BytesBase64
internal import BytesCrypto
internal import HTTPBytes

/// Ways to say who's asking.
public struct AuthenticationSchemes: OptionSet, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let basic = Self(rawValue: 1), digest = Self(rawValue: 2), bearer = Self(rawValue: 4)
    /// Negotiate (RFC 4559): who the user is by the tickets of their Kerberos realm, whatever name and password there are. Only for the origin that's asked first, and the user's own proxy, by their names.
    public static let negotiate = Self(rawValue: 8)
    /// The best of what the server offers, which a first request without credentials asks. (`--anyauth` is this and ``negotiate``, which goes by what isn't given here.)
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
/// A class: the request's writer and the response's reader share it, and the fields it made are cleared with it. It's one transfer's, which one thread at a time works on (hence `@unchecked`).
final class Authentication: @unchecked Sendable {
    /// One end that may want to know: the server, or the proxy.
    struct Party {
        var credentials: Credentials?
        var bearer: SecretBytes?
        /// Who Negotiate is for, if it may be used here.
        private(set) var target: NegotiationTarget?
        /// What made the last token, which there may be an answer to, and the next one, if it's made already.
        private var negotiation: Negotiation?, token: SecretBytes?
        /// Why there's no token, until it's told.
        var failure: String?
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

        /// Clears what ``value`` was made of.
        mutating func clear() {
            secureZero(&value)
            value.removeAll(keepingCapacity: true)
        }

        /// Makes the request's field.
        ///
        /// - Returns: Whether the other end is still to be asked for its nonce.
        mutating func prepare(method: RawSpan, target: RawSpan) -> Bool {
            clear()
            hasReadDigest = false
            guard !isEmpty else {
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
                if let credentials, !isOverridden { credentials.appendBasicAuthorization(to: &value) }
                isDone = true
            case .bearer:
                if !isOverridden, let bearer {
                    value.reserveCapacity(7 &+ bearer.byteCount)
                    value.append(ascii: "Bearer ")
                    bearer.withBytes { value.append(copying: $0) }
                }
                isDone = true
            case .negotiate:
                isDone = true
                guard !isOverridden, token != nil || makeToken(), let token else { break }
                self.token = nil
                let byteCount = Base64.encodedByteCount(of: token.byteCount)
                value.reserveCapacity(10 &+ byteCount)
                value.append(ascii: "Negotiate ")
                // Can't throw: exactly the room the characters need.
                token.withBytes { bytes in try! value.append(alignedByteCapacity: byteCount) { writer throws(BytesError) in try Base64.encode(bytes, into: &writer) } }
            default: break
            }
            return false
        }

        /// Makes the first token for ``target``: each request has one of its own.
        ///
        /// - Returns: Whether there's one.
        private mutating func makeToken() -> Bool {
            guard let target else { return false }
            do {
                let negotiation = try Negotiation(target)
                token = try negotiation.nextToken()
                self.negotiation = negotiation
            } catch { failure = error.words }
            return token != nil
        }

        /// Reads what a service says to the last token.
        ///
        /// - Returns: Whether there's something to say to that.
        private mutating func receiveAnswer(_ text: RawSpan) -> Bool {
            guard let negotiation, let answer = try? Base64.decodedBytes(text), !answer.isEmpty else { return false }
            do { token = try negotiation.nextToken(after: answer) } catch { failure = error.words }
            return token != nil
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
                } else if Self.isScheme("Negotiate", rest) {
                    offered.insert(.negotiate)
                    let answer = rest.extracting(droppingFirst: 9).trimmingASCIIBlanks()
                    if picked == .negotiate, !receiveAnswer(HTTPToken.prefix(answer, upTo: UInt8(ascii: ","))) { isFine = false }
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
            guard text.byteCount >= count, text.extracting(first: count).equalsIgnoringASCIICase(name.bytes) else { return false }
            guard text.byteCount > count else { return true }
            let next = text.byte(at: count)
            return !next.isASCIILetter && !next.isASCIIDigit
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
                    while position < field.byteCount, field.byte(at: position).isASCIIBlank { position += 1 }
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
            // (Without a token it's another's turn: curl asks for nothing then.)
            if usable.contains(.negotiate), !isOverridden, token != nil || makeToken() { picked = .negotiate
            } else if usable.contains(.bearer), bearer != nil { picked = .bearer
            } else if usable.contains(.digest), credentials != nil { picked = .digest
            } else if usable.contains(.basic), credentials != nil { picked = .basic
            } else {
                picked = .unusable
                return false
            }
            return true
        }

        /// Another server's hop: its own credentials, and nothing of the last one's challenge.
        mutating func change(credentials: Credentials?, bearer: SecretBytes?, target: NegotiationTarget?, isSameOrigin: Bool) {
            if target != self.target { (negotiation, token) = (nil, nil) }
            self.target = target
            if !isSameOrigin || self.credentials != credentials { digest = DigestChallenge() }
            self.credentials = credentials
            self.bearer = bearer
        }

        /// Whether ``value`` is a token of Negotiate's.
        var sendsToken: Bool { picked == .negotiate && !value.isEmpty }
        var isEmpty: Bool { credentials == nil && bearer == nil && target == nil }
    }

    var server = Party(), proxy = Party()

    /// What was sent wasn't right: nothing is tried again.
    private(set) var hasProblem = false
    /// The request goes without its body: its answer is the challenge.
    private(set) var isProbe = false
    /// The response's request is to be made again, with what it said.
    private(set) var asksAgain = false

    /// What to tell the user about, once: that there's no token, and why.
    func takeFailure() -> String? {
        guard let failure = server.failure ?? proxy.failure else { return nil }
        (server.failure, proxy.failure) = (nil, nil)
        return failure
    }

    deinit {
        server.clear()
        proxy.clear()
    }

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

    private(set) var nonce: [UInt8] = []
    private var realm: [UInt8] = [], opaque: [UInt8] = []
    /// As the server spelled it, or empty: MD5 then.
    private var algorithmName: [UInt8] = []
    private var algorithm = HashAlgorithm.md5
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
                    if $0.equalsIgnoringASCIICase("auth") { hasAuth = true }
                    if $0.equalsIgnoringASCIICase("auth-int") { hasAuthInt = true }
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

    private static func equals(_ value: [UInt8], _ text: StaticString) -> Bool { value.span.bytes.equalsIgnoringASCIICase(text.bytes) }

    /// The next `name=value`, the value with or without quotes; `nil` at the end, or at what isn't one.
    private static func parameter(in text: RawSpan, _ position: inout Int) -> (name: [UInt8], value: [UInt8])? {
        while position < text.byteCount, text.byte(at: position).isASCIIBlank || text.byte(at: position) == UInt8(ascii: ",") { position += 1 }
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
        count.append(asciiHexadecimal: UInt(useCount), minimumWidth: 8)

        // (What the password is in, and what's as good as the password: each in room made for all of it, and cleared.)
        var secret: [UInt8] = []
        secret.reserveCapacity(credentials.user.count &+ realm.count &+ credentials.password.byteCount &+ 2)
        secret += credentials.user
        secret += colon
        secret += realm
        secret += colon
        credentials.password.withBytes { secret.append(copying: $0) }
        var key = hash(secret)
        secureZero(&secret)
        defer { secureZero(&key) }
        if isSession {
            var session = Self.joined([key, nonce, clientNonce])
            secureZero(&key)
            key = hash(session)
            secureZero(&session)
        }
        var request = [UInt8](copying: method) + colon + target
        // (The body's hash would be of all of it, before any is sent: as curl, an empty one's.)
        if protection.count > 4 { request += colon + hash([]) }
        var proof = Self.joined(hasProtection ? [key, nonce, count, clientNonce, protection, hash(request)] : [key, nonce, hash(request)])
        defer { secureZero(&proof) }

        output.append(ascii: "Digest username=\"")
        Self.appendQuoted(hidesUser ? hash(credentials.user + colon + realm) : credentials.user, to: &output)
        output.append(ascii: "\", realm=\"")
        Self.appendQuoted(realm, to: &output)
        output.append(ascii: "\", nonce=\"")
        Self.appendQuoted(nonce, to: &output)
        output.append(ascii: "\", uri=\"")
        Self.appendQuoted(target, to: &output)
        if hasProtection {
            output.append(ascii: "\", cnonce=\"")
            output += clientNonce
            output.append(ascii: "\", nc=")
            output += count
            output.append(ascii: ", qop=")
            output += protection
            output.append(ascii: ", response=\"")
        } else {
            output.append(ascii: "\", response=\"")
        }
        output += hash(proof)
        output.append(ascii: "\"")
        if hasOpaque {
            output.append(ascii: ", opaque=\"")
            Self.appendQuoted(opaque, to: &output)
            output.append(ascii: "\"")
        }
        if !algorithmName.isEmpty {
            output.append(ascii: ", algorithm=")
            output += algorithmName
        }
        if hidesUser { output.append(ascii: ", userhash=true") }
    }

    /// `parts` with a colon between them, in one allocation: nothing is left of what it would have grown out of.
    private static func joined(_ parts: [[UInt8]]) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(parts.reduce(parts.count) { $0 &+ $1.count })
        for (index, part) in parts.enumerated() {
            if index > 0 { result.append(UInt8(ascii: ":")) }
            result += part
        }
        return result
    }

    /// `bytes`' hash in hexadecimal.
    private func hash(_ bytes: [UInt8]) -> [UInt8] {
        let digest = algorithm.hash(bytes.span.bytes)
        return Self.hexadecimal(digest.bytes)
    }

    private static func hexadecimal(_ bytes: RawSpan) -> [UInt8] {
        var text: [UInt8] = []
        text.reserveCapacity(bytes.byteCount * 2)
        text.append(asciiHexadecimalOf: bytes)
        return text
    }

    private static let notControls = HTTPPercentEncoding.ByteSet(0x00...0x1F).union(.init(0x7F...0x7F)).inverted

    /// What goes between quotes: quotes and backslashes with a backslash, and controls, which no field may have, as `%XX`.
    private static func appendQuoted(_ text: [UInt8], to output: inout [UInt8]) {
        var escaped: [UInt8] = []
        escaped.reserveCapacity(text.count)
        for byte in text {
            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") { escaped.append(UInt8(ascii: "\\")) }
            escaped.append(byte)
        }
        HTTPPercentEncoding.append(escaped.span.bytes, keeping: notControls, to: &output)
    }
}
