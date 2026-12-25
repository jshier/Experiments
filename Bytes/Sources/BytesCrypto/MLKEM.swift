public import Bytes

// ML-KEM (FIPS 203), the lattice key encapsulation that quantum computers aren't known to break: what TLS pairs with X25519 (`X25519MLKEM768`).
//
// Constant time in every secret: the arithmetic (MLKEMRing.swift) and the noise (MLKEMSampling.swift) are straight lines, and a
// ciphertext that fails the re-encryption check is answered like any other, with a secret chosen by a mask (implicit rejection). What
// branches is public: the matrix's sampling, from a seed the public key shows. `Tools/ct-check` counts the same instructions
// for every secret (Bytes/ct-gates.tsv).

/// ML-KEM-768 (FIPS 203): a key encapsulation mechanism secure against quantum computers, as far as anyone knows.
///
/// ```swift
/// let privateKey = MLKEM768.PrivateKey()
/// send(privateKey.publicKey.rawBytes)                                     // 1,184 bytes
///
/// let publicKey = try MLKEM768.PublicKey(rawRepresentation: received)     // The other side
/// let (ciphertext, secret) = publicKey.encapsulate()                      // 1,088 bytes and 32
/// send(ciphertext)
///
/// let secret = try privateKey.decapsulate(receivedCiphertext)             // The same 32
/// ```
///
/// A ciphertext that was tampered with isn't an error: it gives a secret nobody else has, and what's encrypted with that fails
/// (FIPS 203, 6.3). A private key is one allocation; besides it, only the array forms allocate. Constant-time in the secrets.
public enum MLKEM768 {
    /// The length of a public key's bytes.
    public static var publicKeyByteCount: Int { 1184 }
    /// The length of a ciphertext.
    public static var ciphertextByteCount: Int { 1088 }

    /// A public key ("encapsulation key").
    public struct PublicKey: Sendable, Equatable {
        /// The key's 1,184 bytes.
        public let rawBytes: InlineArray<1184, UInt8>

        init(checked bytes: InlineArray<1184, UInt8>) {
            rawBytes = bytes
        }

        /// A key from its bytes, checked as FIPS 203, 7.2 requires: their count, and that every number in them is below the modulus.
        ///
        /// - Parameter rawRepresentation: 1,184 bytes.
        /// - Throws: ``BytesError/invalidValue`` for anything else.
        public init(rawRepresentation: RawSpan) throws(BytesError) {
            guard rawRepresentation.byteCount == 1184 else { throw .invalidValue }
            rawBytes = inlineBytes { $0.copyBytes(from: rawRepresentation, toByteOffset: 0) }
            guard MLKEMScheme.isValidPublicKey(rawBytes.span.bytes) else { throw .invalidValue }
        }

        /// The key's bytes.
        public var rawRepresentation: [UInt8] { [UInt8](copying: rawBytes.span.bytes) }

        /// Makes a new shared secret, and the ciphertext that gives it to the private key's owner.
        ///
        /// - Returns: The ciphertext to send, and the secret: 32 bytes, uniformly random, the caller's to clear.
        public func encapsulate() -> (ciphertext: InlineArray<1088, UInt8>, sharedSecret: InlineArray<32, UInt8>) {
            encapsulate { MLKEMScheme.random(into: $0) }
        }

        /// The same from a given message: for tests (FIPS 203, algorithm 17).
        package func encapsulate(message: SIMD4<UInt64>) -> (ciphertext: InlineArray<1088, UInt8>, sharedSecret: InlineArray<32, UInt8>) {
            encapsulate { $0.store(message, at: 0) }
        }

        /// The same with the message written by `fill` where the algorithm wants it, so that there is no other copy.
        @inline(__always)
        private func encapsulate(_ fill: (MLKEMMemory) -> Void) -> (ciphertext: InlineArray<1088, UInt8>, sharedSecret: InlineArray<32, UInt8>) {
            erasingDeadStack {
                var ciphertext = InlineArray<1088, UInt8>(repeating: 0)
                var matrix = InlineArray<288, MLKEMLanes>(repeating: MLKEMLanes())
                var row = InlineArray<96, MLKEMLanes>(repeating: MLKEMLanes())
                var work = InlineArray<480, MLKEMLanes>(repeating: MLKEMLanes())
                let secret: InlineArray<32, UInt8> = inlineBytes { output in
                    withDataIndependentTiming {
                        MLKEMScheme.encapsulate(rawBytes.span.bytes, into: &ciphertext, &output, matrix: &matrix, row: &row, work: &work, message: fill)
                    }
                }
                return (ciphertext, secret)
            }
        }

        /// Whether two keys are the same bytes (public values: not constant-time).
        public static func ==(a: Self, b: Self) -> Bool { constantTimeEquals(a.rawBytes.span.bytes, b.rawBytes.span.bytes) }
    }

    /// A private key ("decapsulation key"), with its public key.
    ///
    /// Copies share one allocation of 10 KB, cleared when the last goes: the secret, and what decapsulating takes from the public key,
    /// kept so as not to compute it twice.
    public struct PrivateKey: @unchecked Sendable {
        // @unchecked: the storage is written while it's made and when its last reference goes, by whoever has the only one. All else gets views
        // of it that can't write, so any number of threads may use a key at once.
        private let storage: Storage

        /// A random key from the system's secure generator.
        public init() {
            storage = withDataIndependentTiming {
                Storage.make { seeds in
                    MLKEMScheme.random(into: seeds.part(0, 2))
                    MLKEMScheme.random(into: seeds.part(2, 2))
                }
            }
        }

        /// A key from its 64-byte seed, d and z (FIPS 203, algorithm 16; CryptoKit's `seedRepresentation`).
        ///
        /// - Parameter seedRepresentation: 64 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length.
        public init(seedRepresentation: RawSpan) throws(BytesError) {
            guard seedRepresentation.byteCount == 64 else { throw .invalidValue }
            storage = withDataIndependentTiming {
                Storage.make { seeds in
                    MLKEMScheme.load(seedRepresentation, at: 0, into: seeds.part(0, 2))
                    MLKEMScheme.load(seedRepresentation, at: 32, into: seeds.part(2, 2))
                }
            }
        }

        /// A key from ρ, which is public, and σ, which isn't: apart for the constant-time check.
        package init(matrixSeed: SIMD4<UInt64>, noiseSeed: SIMD4<UInt64>, rejection: SIMD4<UInt64>) {
            storage = withDataIndependentTiming { Storage.make(matrixSeed: matrixSeed, noiseSeed: noiseSeed, rejection: rejection) }
        }

        /// A key from FIPS 203's 2,400-byte form: the secret vector, the public key, its hash, and z. Checked as 7.3 requires.
        ///
        /// - Parameter expandedRepresentation: 2,400 bytes.
        /// - Throws: ``BytesError/invalidValue`` for another length, numbers not below the modulus, or a hash that isn't the public key's.
        public init(expandedRepresentation: RawSpan) throws(BytesError) {
            guard expandedRepresentation.byteCount == 2400, let storage = withDataIndependentTiming({ Storage.make(expanded: expandedRepresentation) }) else { throw .invalidValue }
            self.storage = storage
        }

        /// The public key.
        public var publicKey: PublicKey { PublicKey(checked: storage.header.publicBytes) }

        /// Calls `body` with the 64-byte seed in a buffer cleared afterwards, or returns nil for a key that came in its expanded form.
        ///
        /// - Parameter body: What reads the seed; the span is valid only during the call.
        /// - Returns: What `body` returns.
        /// - Throws: What `body` throws.
        public func withSeedRepresentation<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R? {
            guard storage.header.hasSeed else { return nil }
            var bytes = InlineArray<64, UInt8>(repeating: 0)
            var span = bytes.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            defer { secureZero(&raw) }
            storage.packSeeds(into: &raw)
            return try body(raw.bytes)
        }

        /// Calls `body` with FIPS 203's 2,400-byte form in a buffer cleared afterwards.
        ///
        /// - Parameter body: What reads the key; the span is valid only during the call.
        /// - Returns: What `body` returns.
        /// - Throws: What `body` throws.
        public func withExpandedRepresentation<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
            var bytes = InlineArray<2400, UInt8>(repeating: 0)
            var span = bytes.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            defer { secureZero(&raw) }
            storage.pack(into: &raw)
            return try body(raw.bytes)
        }

        /// The secret a ciphertext encapsulates (FIPS 203, algorithm 21), or, for one ``PublicKey/encapsulate()`` didn't make, 32
        /// bytes only this key can compute. Constant-time in the key and in which of them it was. Allocates nothing.
        ///
        /// - Parameter ciphertext: 1,088 bytes.
        /// - Returns: The shared secret: 32 bytes, the caller's to clear.
        /// - Throws: ``BytesError/invalidValue`` for another length.
        public func decapsulate(_ ciphertext: RawSpan) throws(BytesError) -> InlineArray<32, UInt8> {
            guard ciphertext.byteCount == 1088 else { throw .invalidValue }
            return erasingDeadStack { inlineBytes { output in withDataIndependentTiming { storage.decapsulate(ciphertext, into: &output) } } }
        }
    }

    /// What a private key keeps besides its vectors.
    private struct Header {
        var publicBytes = InlineArray<1184, UInt8>(repeating: 0)
        /// H of the public key.
        var hash = SIMD4<UInt64>()
        /// Whether d is known.
        var hasSeed: Bool
    }

    /// What a private key keeps: the header, and in the same allocation the vectors everything is computed with. Those are used where they are, through
    /// a pointer. (As stored arrays they'd be `inout` arguments, exclusive accesses that two threads with one key may not both have,
    /// or spans, for which the compiler copied all of them, the secret too, to the stack.)
    private final class Storage: ManagedBuffer<Header, MLKEMLanes> {
        /// The prepared secret, the matrix, the public vector, and d and z: one after the other.
        private static var secret: (offset: Int, count: Int) { (0, 144) }
        private static var matrix: (offset: Int, count: Int) { (144, 288) }
        private static var row: (offset: Int, count: Int) { (432, 96) }
        private static var seeds: (offset: Int, count: Int) { (528, 4) }
        private static var vectorCount: Int { 532 }

        /// Calls `body` with the vectors, to be read.
        @inline(__always)
        private func withVectors<R>(_ body: (MLKEMVectors) -> R) -> R {
            // Unsafe: `make` allocated and initialized `vectorCount` elements, aligned as vectors are; nothing writes them until `deinit`, and
            // self is kept alive through the closure, which is all that uses the view.
            unsafe withUnsafeMutablePointerToElements { unsafe body(MLKEMVectors(base: UnsafeRawPointer($0), count: Self.vectorCount)) }
        }

        /// A new key whose vectors and header `fill` writes.
        @inline(__always)
        private static func make(hasSeed: Bool, _ fill: (MLKEMMemory, inout Header) -> Void) -> Storage {
            let buffer = create(minimumCapacity: vectorCount) { _ in Header(hasSeed: hasSeed) }
            // Unsafe: `create` called on this class makes an instance of it.
            let storage = unsafe unsafeDowncast(buffer, to: Storage.self)
            // Unsafe: room for `vectorCount` elements was asked for above, and is initialized before it's viewed; nothing else has a reference yet.
            unsafe storage.withUnsafeMutablePointers { header, elements in
                unsafe elements.initialize(repeating: MLKEMLanes(), count: vectorCount)
                unsafe fill(MLKEMMemory(base: UnsafeMutableRawPointer(elements), count: vectorCount), &header.pointee)
            }
            return storage
        }

        /// The key from ρ and σ in `work`.
        @inline(__always)
        private static func generate(_ vectors: MLKEMMemory, _ header: inout Header, _ work: MLKEMMemory) {
            header.hash = MLKEMScheme.generate(
                secret: vectors.part(secret.offset, secret.count), matrix: vectors.part(matrix.offset, matrix.count),
                row: vectors.part(row.offset, row.count), publicKey: &header.publicBytes, work: work
            )
        }

        /// A key from d and z, which `fill` writes.
        static func make(_ fill: (MLKEMMemory) -> Void) -> Storage {
            make(hasSeed: true) { vectors, header in
                let seeds = vectors.part(seeds.offset, seeds.count)
                fill(seeds)
                var work = InlineArray<196, MLKEMLanes>(repeating: MLKEMLanes())
                withMLKEMMemory(&work) { work in
                    MLKEMSampling.expand(seeds.vectors.part(0, 2), UInt8(MLKEMScheme.rank), into: work.part(192, 4))
                    generate(vectors, &header, work)
                }
                secureZero(&work)
            }
        }

        /// A key from what d expands to.
        static func make(matrixSeed: SIMD4<UInt64>, noiseSeed: SIMD4<UInt64>, rejection: SIMD4<UInt64>) -> Storage {
            make(hasSeed: false) { vectors, header in
                vectors.store(rejection, at: seeds.offset &+ 2)
                var work = InlineArray<196, MLKEMLanes>(repeating: MLKEMLanes())
                withMLKEMMemory(&work) { work in
                    work.store(matrixSeed, at: 192)
                    work.store(noiseSeed, at: 194)
                    generate(vectors, &header, work)
                }
                secureZero(&work)
            }
        }

        static func make(expanded: RawSpan) -> Storage? {
            var isValid = false
            let storage = make(hasSeed: false) { vectors, header in
                let publicBytes = expanded.extracting(1152..<2336)
                header.publicBytes = inlineBytes { $0.copyBytes(from: publicBytes, toByteOffset: 0) }
                header.hash = MLKEMScheme.words(expanded, at: 2336)
                MLKEMScheme.load(expanded, at: 2368, into: vectors.part(seeds.offset &+ 2, 2))
                var work = InlineArray<96, MLKEMLanes>(repeating: MLKEMLanes())
                isValid = withMLKEMMemory(&work) { work in
                    MLKEMScheme.load(
                        secretBytes: expanded, publicKey: publicBytes, hash: header.hash, secret: vectors.part(secret.offset, secret.count),
                        matrix: vectors.part(matrix.offset, matrix.count), row: vectors.part(row.offset, row.count), work: work
                    )
                }
                secureZero(&work)
            }
            return isValid ? storage : nil
        }

        deinit {
            // Unsafe: the elements `make` initialized, with no other reference left. (They need no deinitializing.)
            unsafe withUnsafeMutablePointerToElements { elements in
                let bytes = unsafe UnsafeMutableRawBufferPointer(start: elements, count: 16 &* Self.vectorCount)
                var span = unsafe bytes.mutableBytes
                secureZero(&span)
            }
        }

        func packSeeds(into output: inout MutableRawSpan) {
            withVectors { vectors in
                MLKEMScheme.store(vectors.part(Self.seeds.offset, 2), into: &output, at: 0)
                MLKEMScheme.store(vectors.part(Self.seeds.offset &+ 2, 2), into: &output, at: 32)
            }
        }

        func pack(into output: inout MutableRawSpan) {
            withVectors { vectors in
                MLKEMScheme.packSecret(vectors.part(Self.secret.offset, Self.secret.count), into: &output)
                MLKEMScheme.store(vectors.part(Self.seeds.offset &+ 2, 2), into: &output, at: 2368)
            }
            let publicBytes = header.publicBytes
            output.copyBytes(from: publicBytes.span.bytes, toByteOffset: 1152)
            MLKEMScheme.store(header.hash, into: &output, at: 2336)
        }

        func decapsulate(_ ciphertext: RawSpan, into sharedSecret: inout MutableRawSpan) {
            // z and the ciphertext, hashed together; and the ciphertext made again.
            var message = InlineArray<1120, UInt8>(repeating: 0)
            var again = InlineArray<1088, UInt8>(repeating: 0)
            var work = InlineArray<480, MLKEMLanes>(repeating: MLKEMLanes())
            withVectors { vectors in
                MLKEMScheme.decapsulate(
                    ciphertext, secret: vectors.part(Self.secret.offset, Self.secret.count), matrix: vectors.part(Self.matrix.offset, Self.matrix.count),
                    row: vectors.part(Self.row.offset, Self.row.count), hash: header.hash, rejection: vectors.part(Self.seeds.offset &+ 2, 2),
                    message: &message, again: &again, work: &work, into: &sharedSecret
                )
            }
            secureZero(&work)
            secureZero(&message)
            secureZero(&again)
        }
    }
}
