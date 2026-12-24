import Bytes

// What key files are encrypted with, a password's key and a block cipher in CBC mode: PBES2 (RFC 8018, 6.2; RFC 7914 for scrypt), which every tool writes
// now, and PKCS #12's own (RFC 7292, appendices B and C), which OpenSSL before 3.0 and Keychain Access write. (PBES1, with single DES, isn't here.)

enum PasswordEncryption {
    /// A password as both kinds of derivation take it. A secret: whoever makes one clears it.
    struct Password: ~Copyable {
        /// As it was given.
        private(set) var bytes: [UInt8]
        /// PKCS #12's: UTF-16, big-endian, with a zero at the end.
        var wide: [UInt8]
        /// The iterations a file may still ask for, all its keys together.
        private(set) var remainingIterationCount = 10_000_000
        /// Whether what was thrown came of the password, and not of a file that's malformed: DER's reader throws ``BytesError/mismatch`` too.
        private(set) var isWrong = false

        init(_ password: RawSpan) {
            bytes = [UInt8](copying: password)
            wide = []
            wide.reserveCapacity(2 &* bytes.count &+ 2)
            // (Bytes that aren't UTF-8 are taken for Latin-1, as OpenSSL takes them. No `String`: it would leave a copy behind.)
            if let text = try? UTF8Span(validating: bytes.span) {
                var scalars = text.makeUnicodeScalarIterator()
                while let scalar = scalars.next() {
                    for unit in UTF16.encode(scalar) ?? UTF16.encodedReplacementCharacter {
                        wide.append(UInt8(unit &>> 8))
                        wide.append(UInt8(truncatingIfNeeded: unit))
                    }
                }
            } else {
                for byte in bytes {
                    wide.append(0)
                    wide.append(byte)
                }
            }
            wide.append(0)
            wide.append(0)
        }

        /// What to throw for a wrong password.
        mutating func refuse() -> BytesError {
            isWrong = true
            return .mismatch
        }

        /// What to throw for `error`: the password's fault only if it was.
        func reason(for error: BytesError) -> BytesError { error == .mismatch && !isWrong ? .invalidValue : error }

        /// Takes a derivation's work from what's left, before it's done.
        ///
        /// - Parameters:
        ///   - iterations: How many the file asks for, for each block.
        ///   - blocks: How many digests the key takes.
        mutating func spend(_ iterations: Int, blocks: Int = 1) throws(BytesError) {
            guard iterations >= 1 else { throw .invalidValue }
            guard iterations <= remainingIterationCount / blocks else { throw .limitExceeded }
            remainingIterationCount &-= iterations &* blocks
        }

        mutating func clear() {
            secureZero(&bytes)
            secureZero(&wide)
        }
    }

    enum Cipher {
        case aes(keyByteCount: Int), tripleDES, rc2(keyByteCount: Int)

        var keyByteCount: Int {
            switch self {
            case let .aes(count), let .rc2(count): count
            case .tripleDES: 24
            }
        }
    }

    /// PKCS #8's PrivateKeyInfo out of an EncryptedPrivateKeyInfo.
    ///
    /// - Throws: ``BytesError/mismatch`` for another password's; ``BytesError/invalidValue`` for what's malformed, or encrypted in a way this doesn't know.
    static func decryptInfo(_ der: RawSpan, _ password: inout Password) throws(BytesError) -> [UInt8] {
        var outer = AlignedBytesReader(der)
        var info = try outer.readASN1(.sequence)
        try outer.expectEnd()
        var algorithm = try info.readASN1(.sequence)
        let ciphertext = try info.readASN1Contents(.octetString)
        try info.expectEnd()
        return try decrypt(ciphertext, &algorithm, &password)
    }

    /// Decrypts what an AlgorithmIdentifier says the scheme of.
    static func decrypt(_ ciphertext: RawSpan, _ algorithm: inout AlignedBytesReader, _ password: inout Password) throws(BytesError) -> [UInt8] {
        let scheme = try algorithm.readASN1Contents(.objectIdentifier)
        var parameters = try algorithm.readASN1(.sequence)
        guard !ASN1ObjectIdentifier.pbes2.matches(scheme) else { return try decryptPBES2(ciphertext, &parameters, &password) }

        let cipher: Cipher, keyByteCount: Int
        if ASN1ObjectIdentifier.sha1With3KeyTripleDES.matches(scheme) {
            (cipher, keyByteCount) = (.tripleDES, 24)
        } else if ASN1ObjectIdentifier.sha1With2KeyTripleDES.matches(scheme) {
            (cipher, keyByteCount) = (.tripleDES, 16)
        } else if ASN1ObjectIdentifier.sha1With128BitRC2.matches(scheme) {
            (cipher, keyByteCount) = (.rc2(keyByteCount: 16), 16)
        } else if ASN1ObjectIdentifier.sha1With40BitRC2.matches(scheme) {
            (cipher, keyByteCount) = (.rc2(keyByteCount: 5), 5)
        } else {
            throw .invalidValue
        }
        let salt = try parameters.readASN1Contents(.octetString), iterations = try parameters.readASN1SmallInteger()
        // (Up to two digests for the key, one for the vector.)
        try password.spend(iterations, blocks: 3)
        var key = derive(SHA1.self, .key, password.wide, salt: salt, iterations, count: keyByteCount, capacity: 24)
        defer { secureZero(&key) }
        // (Two keys: the first is the third as well.)
        if keyByteCount == 16, case .tripleDES = cipher {
            for index in 0..<8 { key.append(key[index]) }
        }
        let iv = derive(SHA1.self, .initializationVector, password.wide, salt: salt, iterations, count: 8)
        do {
            return try decryptCBC(ciphertext, cipher, key: key.span.bytes, iv: iv.span.bytes)
        } catch {
            throw error == .mismatch ? password.refuse() : error
        }
    }

    private static func decryptPBES2(_ ciphertext: RawSpan, _ parameters: inout AlignedBytesReader, _ password: inout Password) throws(BytesError) -> [UInt8] {
        var derivation = try parameters.readASN1(.sequence)
        var encryption = try parameters.readASN1(.sequence)
        let identifier = try encryption.readASN1Contents(.objectIdentifier)
        let cipher: Cipher
        if ASN1ObjectIdentifier.aes128CBC.matches(identifier) {
            cipher = .aes(keyByteCount: 16)
        } else if ASN1ObjectIdentifier.aes192CBC.matches(identifier) {
            cipher = .aes(keyByteCount: 24)
        } else if ASN1ObjectIdentifier.aes256CBC.matches(identifier) {
            cipher = .aes(keyByteCount: 32)
        } else if ASN1ObjectIdentifier.tripleDESCBC.matches(identifier) {
            cipher = .tripleDES
        } else {
            throw .invalidValue
        }
        let iv = try encryption.readASN1Contents(.octetString)

        var storage = InlineArray<32, UInt8>(repeating: 0)
        var span = storage.mutableSpan
        var whole = MutableRawSpan(mutating: &span)
        defer { secureZero(&whole) }
        do {
            var key = whole._mutatingExtracting(first: cipher.keyByteCount)
            try deriveKey(&derivation, password: &password, into: &key)
        }
        do {
            return try decryptCBC(ciphertext, cipher, key: whole.bytes.extracting(first: cipher.keyByteCount), iv: iv)
        } catch {
            throw error == .mismatch ? password.refuse() : error
        }
    }

    /// The key from a PBES2 key derivation's AlgorithmIdentifier: PBKDF2, or scrypt.
    static func deriveKey(_ algorithm: inout AlignedBytesReader, password: inout Password, into key: inout MutableRawSpan) throws(BytesError) {
        let identifier = try algorithm.readASN1Contents(.objectIdentifier)
        var parameters = try algorithm.readASN1(.sequence)
        let salt = try parameters.readASN1Contents(.octetString)
        if ASN1ObjectIdentifier.scrypt.matches(identifier) {
            let n = try parameters.readASN1SmallInteger(), r = try parameters.readASN1SmallInteger(), p = try parameters.readASN1SmallInteger()
            if parameters.nextASN1Tag == .integer { guard try parameters.readASN1SmallInteger() == key.byteCount else { throw .invalidValue } }
            // OpenSSL's own limit is 32 MB of memory. This is a file's claim about how much work to do for it: at most 256 MB, and two
            // seconds or so.
            guard n >= 0, r >= 0, p >= 0, n <= 1 << 20, r <= 64, p <= 64, n &* r <= 1 << 21, n &* r &* p <= 1 << 23 else { throw .limitExceeded }
            // (A block of its memory takes about as long as an iteration.)
            try password.spend(max(1, n &* r &* p))
            let password = password.bytes.span.bytes
            try Scrypt.deriveKey(password: password, salt: salt, cost: n, blockSize: r, parallelism: p, into: &key)
            return
        }
        guard ASN1ObjectIdentifier.pbkdf2.matches(identifier) else { throw .invalidValue }
        let iterations = try parameters.readASN1SmallInteger()
        if parameters.nextASN1Tag == .integer { guard try parameters.readASN1SmallInteger() == key.byteCount else { throw .invalidValue } }
        // (As many digests as SHA-1 takes, the shortest.)
        try password.spend(iterations, blocks: (key.byteCount &+ SHA1.digestByteCount &- 1) / SHA1.digestByteCount)
        let password = password.bytes.span.bytes
        // HMAC-SHA1 is the default (RFC 8018, A.2).
        guard parameters.nextASN1Tag != nil else {
            PBKDF2.deriveKey(SHA1.self, password: password, salt: salt, iterations: iterations, into: &key)
            return
        }
        var function = try parameters.readASN1(.sequence)
        let hash = try function.readASN1Contents(.objectIdentifier)
        if ASN1ObjectIdentifier.hmacWithSHA1.matches(hash) {
            PBKDF2.deriveKey(SHA1.self, password: password, salt: salt, iterations: iterations, into: &key)
        } else if ASN1ObjectIdentifier.hmacWithSHA256.matches(hash) {
            PBKDF2.deriveKey(SHA256.self, password: password, salt: salt, iterations: iterations, into: &key)
        } else if ASN1ObjectIdentifier.hmacWithSHA384.matches(hash) {
            PBKDF2.deriveKey(SHA384.self, password: password, salt: salt, iterations: iterations, into: &key)
        } else if ASN1ObjectIdentifier.hmacWithSHA512.matches(hash) {
            PBKDF2.deriveKey(SHA512.self, password: password, salt: salt, iterations: iterations, into: &key)
        } else {
            throw .invalidValue
        }
    }

    /// What PKCS #12's derivation makes, each its own even from the same password and salt (RFC 7292, B.3).
    enum Purpose: UInt8 { case key = 1, initializationVector, mac }

    /// PKCS #12's key derivation (RFC 7292, B.2).
    ///
    /// - Precondition: `iterations` is at least 1.
    /// - Parameter capacity: Room for more than `count` bytes: an array that grows leaves the key behind.
    static func derive<H: HashFunction>(
        _: H.Type, _ purpose: Purpose, _ password: [UInt8], salt: RawSpan, _ iterations: Int, count: Int, capacity: Int = 0
    ) -> [UInt8] {
        let blockByteCount = H.blockByteCount
        let diversifier = [UInt8](repeating: purpose.rawValue, count: blockByteCount)
        // The salt, then the password, each repeated to whole blocks.
        var input: [UInt8] = []
        let saltCount = (salt.byteCount &+ blockByteCount &- 1) / blockByteCount &* blockByteCount
        let passwordCount = (password.count &+ blockByteCount &- 1) / blockByteCount &* blockByteCount
        input.reserveCapacity(saltCount &+ passwordCount)
        for index in 0..<saltCount { input.append(salt.byte(at: index % salt.byteCount)) }
        for index in 0..<passwordCount { input.append(password[index % password.count]) }
        defer { secureZero(&input) }

        var derived: [UInt8] = [], digest = [UInt8](repeating: 0, count: H.digestByteCount)
        derived.reserveCapacity(max(count, capacity))
        defer { secureZero(&digest) }
        while true {
            for iteration in 0..<iterations {
                var hash = H()
                if iteration == 0 {
                    hash.update(diversifier.span.bytes)
                    hash.update(input.span.bytes)
                } else {
                    hash.update(digest.span.bytes)
                }
                var span = digest.mutableSpan
                var bytes = MutableRawSpan(mutating: &span)
                hash.finalize(into: &bytes)
            }
            for byte in digest.prefix(count &- derived.count) { derived.append(byte) }
            guard derived.count < count else { return derived }
            // Each block of the input, a big-endian number, plus the digest repeated to a block, plus one.
            for block in stride(from: 0, to: input.count, by: blockByteCount) {
                var carry: UInt16 = 1
                for index in stride(from: blockByteCount &- 1, through: 0, by: -1) {
                    carry &+= UInt16(input[block &+ index]) &+ UInt16(digest[index % digest.count])
                    input[block &+ index] = UInt8(truncatingIfNeeded: carry)
                    carry &>>= 8
                }
            }
        }
    }

    /// CBC's plaintext, its padding (RFC 5652, 6.3) taken off. A wrong password shows in that, or in what it decrypts to not being a
    /// SEQUENCE: one in 65,536 passes for DER's first bytes, and fails in what parses it.
    static func decryptCBC(_ ciphertext: RawSpan, _ cipher: Cipher, key: RawSpan, iv: RawSpan) throws(BytesError) -> [UInt8] {
        let blockByteCount = if case .aes = cipher { 16 } else { 8 }
        guard iv.byteCount == blockByteCount, ciphertext.byteCount >= blockByteCount, ciphertext.byteCount.isMultiple(of: blockByteCount) else { throw .invalidValue }
        var plaintext: [UInt8]
        switch cipher {
        case .aes:
            plaintext = [UInt8](copying: ciphertext)
            var decryptor = AES.CBCDecryptor(key: key, iv: iv)
            var span = plaintext.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            decryptor.decrypt(&bytes)
        case .tripleDES:
            var cipher = TripleDES(key: key)
            defer { cipher.clear() }
            plaintext = cipher.decryptCBC(ciphertext, iv: iv)
        case .rc2:
            var cipher = RC2(key: key)
            defer { cipher.clear() }
            plaintext = cipher.decryptCBC(ciphertext, iv: iv)
        }
        // (Nobody can ask this about more than one file of the user's own: no padding oracle.)
        let padding = Int(plaintext.last ?? 0)
        guard (1...blockByteCount).contains(padding), plaintext.suffix(padding).allSatisfy({ Int($0) == padding }), plaintext.first == ASN1Tag.sequence.rawValue else {
            secureZero(&plaintext)
            throw .mismatch
        }
        plaintext.removeLast(padding)
        return plaintext
    }
}

extension ASN1ObjectIdentifier {
    /// `1.2.840.113549.1.5.13`, `.12`, `.14`: RFC 8018's PBES2, PBKDF2, and PBMAC1.
    static var pbes2: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0D]) }
    static var pbkdf2: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0C]) }
    static var pbmac1: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0E]) }
    /// `1.3.6.1.4.1.11591.4.11`: RFC 7914's.
    static var scrypt: Self { Self(known: [0x2B, 0x06, 0x01, 0x04, 0x01, 0xDA, 0x47, 0x04, 0x0B]) }
    /// `1.2.840.113549.2.7`, `.9`, `.10`, `.11`.
    static var hmacWithSHA1: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x07]) }
    static var hmacWithSHA256: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x09]) }
    static var hmacWithSHA384: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x0A]) }
    static var hmacWithSHA512: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x0B]) }
    /// `2.16.840.1.101.3.4.1.2`, `.22`, `.42`.
    static var aes128CBC: Self { Self(known: [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x02]) }
    static var aes192CBC: Self { Self(known: [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x16]) }
    static var aes256CBC: Self { Self(known: [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x2A]) }
    /// `1.2.840.113549.3.7`: `des-ede3-cbc`.
    static var tripleDESCBC: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x03, 0x07]) }
    /// `1.2.840.113549.1.12.1.3` to `.6`: PKCS #12's own schemes.
    static var sha1With3KeyTripleDES: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x01, 0x03]) }
    static var sha1With2KeyTripleDES: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x01, 0x04]) }
    static var sha1With128BitRC2: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x01, 0x05]) }
    static var sha1With40BitRC2: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x01, 0x06]) }
    /// `1.2.840.113549.1.7.1`, `.6`: PKCS #7's contents, as they are and encrypted.
    static var pkcs7Data: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]) }
    static var pkcs7EncryptedData: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x06]) }
    /// `1.2.840.113549.1.12.10.1.1`, `.2`, `.3`, and `.6`: PKCS #12's bags.
    static var keyBag: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x01]) }
    static var shroudedKeyBag: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x02]) }
    static var safeContentsBag: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x06]) }
    static var certificateBag: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x03]) }
    /// `1.2.840.113549.1.9.22.1`.
    static var x509Certificate: Self { Self(known: [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x16, 0x01]) }
}
