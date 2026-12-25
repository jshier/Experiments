internal import Bytes

/// A hash function chosen while the program runs: by a file's or a server's word for it, an object identifier or a name.
///
/// ```swift
/// let algorithm: HashAlgorithm = isLegacy ? .sha1 : .sha256
/// let digest = algorithm.hash(message)
/// digest.bytes // `algorithm.digestByteCount` of them
/// ```
///
/// Where the function is known when the code is written, the types are the ones to use (``SHA256``, ``HMAC``, ``PBKDF2``): this chooses among them once per
/// call, with nothing allocated. Which functions are good enough for a purpose is its user's to say: a signature's are ``RSA/DigestAlgorithm``.
public enum HashAlgorithm: Sendable, Hashable, BitwiseCopyable {
    /// MD5 (16 bytes). Broken: only for what already uses it.
    case md5
    /// SHA-1 (20 bytes). Weak: only for what already uses it.
    case sha1
    /// SHA-224 (28 bytes).
    case sha224
    /// SHA-256 (32 bytes).
    case sha256
    /// SHA-384 (48 bytes).
    case sha384
    /// SHA-512 (64 bytes).
    case sha512
    /// SHA-512/256 (32 bytes).
    case sha512_256

    /// The digest's size in bytes: at most 64.
    public var digestByteCount: Int {
        switch self {
        case .md5: 16
        case .sha1: 20
        case .sha224: 28
        case .sha256, .sha512_256: 32
        case .sha384: 48
        case .sha512: 64
        }
    }

    /// A digest, or an HMAC: as long as its function makes them.
    public struct Digest: Sendable, BitwiseCopyable {
        var storage = InlineArray<64, UInt8>(repeating: 0)
        /// Its length.
        public let byteCount: Int

        init(byteCount: Int) { self.byteCount = byteCount }

        /// Its bytes.
        public var bytes: RawSpan {
            @_lifetime(borrow self) get { storage.span.bytes.extracting(first: byteCount) }
        }
    }

    /// Hashes `message`.
    ///
    /// - Parameter message: The message, whole.
    /// - Returns: Its digest.
    public func hash(_ message: RawSpan) -> Digest {
        var digest = Digest(byteCount: digestByteCount)
        hash(message, into: &digest.storage)
        return digest
    }

    /// Hashes `message` into the start of `digest`.
    func hash(_ message: RawSpan, into digest: inout InlineArray<64, UInt8>) {
        func hash<H: HashFunction>(_: H.Type) {
            var span = digest.mutableSpan
            var output = MutableRawSpan(mutating: &span)
            var hash = H()
            hash.update(message)
            hash.finalize(into: &output)
            // (The message may be a secret: a password's digest.)
            secureZero(&hash)
        }
        switch self {
        case .md5: hash(MD5.self)
        case .sha1: hash(SHA1.self)
        case .sha224: hash(SHA224.self)
        case .sha256: hash(SHA256.self)
        case .sha384: hash(SHA384.self)
        case .sha512: hash(SHA512.self)
        case .sha512_256: hash(SHA512_256.self)
        }
    }

    /// The HMAC of `message`, as ``HMAC``'s.
    ///
    /// - Parameters:
    ///   - message: The message, whole.
    ///   - key: The key, of any length.
    /// - Returns: The code. Compare it with ``constantTimeEquals(_:_:)``.
    public func authenticationCode(for message: RawSpan, key: RawSpan) -> Digest {
        var code = Digest(byteCount: digestByteCount)
        func authenticate<H: HashFunction>(_: H.Type) {
            var span = code.storage.mutableSpan
            var output = MutableRawSpan(mutating: &span)
            var hmac = HMAC<H>(key: key)
            hmac.update(message)
            hmac.finalize(into: &output)
            hmac.wipe()
        }
        switch self {
        case .md5: authenticate(MD5.self)
        case .sha1: authenticate(SHA1.self)
        case .sha224: authenticate(SHA224.self)
        case .sha256: authenticate(SHA256.self)
        case .sha384: authenticate(SHA384.self)
        case .sha512: authenticate(SHA512.self)
        case .sha512_256: authenticate(SHA512_256.self)
        }
        return code
    }

    /// Derives a key from a password with PBKDF2, as ``PBKDF2/deriveKey(_:password:salt:iterations:into:)`` with this function's HMAC.
    ///
    /// - Parameters:
    ///   - password: The password.
    ///   - salt: The salt.
    ///   - iterations: How many times the HMAC is applied, at least 1.
    ///   - key: Where the key goes: all of it is filled.
    public func deriveKey(password: RawSpan, salt: RawSpan, iterations: Int, into key: inout MutableRawSpan) {
        switch self {
        case .md5: PBKDF2.deriveKey(MD5.self, password: password, salt: salt, iterations: iterations, into: &key)
        case .sha1: PBKDF2.deriveKey(SHA1.self, password: password, salt: salt, iterations: iterations, into: &key)
        case .sha224: PBKDF2.deriveKey(SHA224.self, password: password, salt: salt, iterations: iterations, into: &key)
        case .sha256: PBKDF2.deriveKey(SHA256.self, password: password, salt: salt, iterations: iterations, into: &key)
        case .sha384: PBKDF2.deriveKey(SHA384.self, password: password, salt: salt, iterations: iterations, into: &key)
        case .sha512: PBKDF2.deriveKey(SHA512.self, password: password, salt: salt, iterations: iterations, into: &key)
        case .sha512_256: PBKDF2.deriveKey(SHA512_256.self, password: password, salt: salt, iterations: iterations, into: &key)
        }
    }

    /// A hash of a message that comes in parts.
    ///
    /// One of a secret (a password, a key's digest) has some of it, or a state made of it, in it: ``wipe()`` clears that.
    public struct Hasher: Sendable, BitwiseCopyable {
        private enum State {
            case md5(MD5), sha1(SHA1), sha224(SHA224), sha256(SHA256), sha384(SHA384), sha512(SHA512), sha512_256(SHA512_256)
        }

        private var state: State
        private let algorithm: HashAlgorithm

        /// Starts one.
        ///
        /// - Parameter algorithm: The function.
        public init(_ algorithm: HashAlgorithm) {
            self.algorithm = algorithm
            state = switch algorithm {
            case .md5: .md5(MD5())
            case .sha1: .sha1(SHA1())
            case .sha224: .sha224(SHA224())
            case .sha256: .sha256(SHA256())
            case .sha384: .sha384(SHA384())
            case .sha512: .sha512(SHA512())
            case .sha512_256: .sha512_256(SHA512_256())
            }
        }

        /// Clears the hash's state, with a store the optimizer keeps, and the stack its calls used (``eraseDeadStack(depth:)``). The hasher can't be used
        /// afterwards; copies of it aren't reached.
        public mutating func wipe() {
            secureZero(&self)
            eraseDeadStack()
        }

        /// Adds `bytes` to the message.
        ///
        /// - Parameter bytes: The message's next bytes.
        public mutating func update(_ bytes: RawSpan) {
            // (Each copy that's changed is cleared once it's been put back.)
            switch state {
            case var .md5(hash):
                hash.update(bytes)
                state = .md5(hash)
                secureZero(&hash)
            case var .sha1(hash):
                hash.update(bytes)
                state = .sha1(hash)
                secureZero(&hash)
            case var .sha224(hash):
                hash.update(bytes)
                state = .sha224(hash)
                secureZero(&hash)
            case var .sha256(hash):
                hash.update(bytes)
                state = .sha256(hash)
                secureZero(&hash)
            case var .sha384(hash):
                hash.update(bytes)
                state = .sha384(hash)
                secureZero(&hash)
            case var .sha512(hash):
                hash.update(bytes)
                state = .sha512(hash)
                secureZero(&hash)
            case var .sha512_256(hash):
                hash.update(bytes)
                state = .sha512_256(hash)
                secureZero(&hash)
            }
        }

        /// The digest of what was added.
        ///
        /// - Returns: The digest. The hasher goes on from where it was.
        public func finalize() -> Digest {
            var digest = Digest(byteCount: algorithm.digestByteCount)
            func finish(_ hash: some HashFunction) {
                var hash = hash, span = digest.storage.mutableSpan
                var output = MutableRawSpan(mutating: &span)
                hash.finalize(into: &output)
                secureZero(&hash)
            }
            switch state {
            case let .md5(hash): finish(hash)
            case let .sha1(hash): finish(hash)
            case let .sha224(hash): finish(hash)
            case let .sha256(hash): finish(hash)
            case let .sha384(hash): finish(hash)
            case let .sha512(hash): finish(hash)
            case let .sha512_256(hash): finish(hash)
            }
            return digest
        }
    }
}

extension HashAlgorithm {
    /// The function of a hash algorithm's object identifier (`id-sha1` and SHA-2's up to `id-sha512`), its contents' bytes; nil for any other.
    init?(hashIdentifier: RawSpan) {
        if ASN1ObjectIdentifier.sha1.matches(hashIdentifier) {
            self = .sha1
        } else if ASN1ObjectIdentifier.sha224.matches(hashIdentifier) {
            self = .sha224
        } else if ASN1ObjectIdentifier.sha256.matches(hashIdentifier) {
            self = .sha256
        } else if ASN1ObjectIdentifier.sha384.matches(hashIdentifier) {
            self = .sha384
        } else if ASN1ObjectIdentifier.sha512.matches(hashIdentifier) {
            self = .sha512
        } else {
            return nil
        }
    }

    /// The function of an HMAC's object identifier (`hmacWithSHA1`, 256, 384, 512), its contents' bytes; nil for any other.
    init?(hmacIdentifier: RawSpan) {
        if ASN1ObjectIdentifier.hmacWithSHA1.matches(hmacIdentifier) {
            self = .sha1
        } else if ASN1ObjectIdentifier.hmacWithSHA256.matches(hmacIdentifier) {
            self = .sha256
        } else if ASN1ObjectIdentifier.hmacWithSHA384.matches(hmacIdentifier) {
            self = .sha384
        } else if ASN1ObjectIdentifier.hmacWithSHA512.matches(hmacIdentifier) {
            self = .sha512
        } else {
            return nil
        }
    }
}
