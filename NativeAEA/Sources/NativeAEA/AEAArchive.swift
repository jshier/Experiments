import Bytes
import BytesCrypto
public import Disk
import Foundation
import Synchronization

/// An opened Apple Encrypted Archive: its prologue verified, its segments indexed.
///
/// Opening reads the prologue and every cluster header (about 18 KB per 256 segments; Xcode's archive has three)
/// with positioned reads, verifies the signature and the header MACs, and keeps each segment's location,
/// checksum, and MAC. Segment data is read later, by ``extract(to:options:)``, ``decrypt(to:range:overwrite:options:)``,
/// ``forEachEntry(options:_:)``, or ``verify(options:)``. Call ``close()`` when done reading.
public final class AEAArchive: Sendable {
    public let prologue: AEAPrologue
    public let rootHeader: AEARootHeader
    /// The segments in order. Their decompressed bytes, concatenated, are an Apple Archive stream.
    public let segments: [AEASegment]
    /// Who signed it, verified: `nil` on the unsigned profiles (1, 3, 5).
    public let signer: AEASigner?
    /// SHA-256 of the prologue as stored: what `aea id` prints.
    public let identifier: InlineArray<32, UInt8>
    /// The archive file.
    public let path: FilePath

    /// Each segment's keys, stored MAC, and checksum: one table, so opening allocates one rather than three. Cleared when the archive
    /// goes.
    let segmentSecrets: SegmentTable
    /// Whether segments (and headers) are encrypted: every profile but 0.
    public let isEncrypted: Bool
    /// The archive file, open for reading (Disk's `InputFile`).
    let file: InputFile
    /// The largest compressed segment's stored size (segments stored as they are left out: they're read into their output
    /// buffers), for sizing read buffers; 0 if every segment is stored.
    public let largestCompressedSegment: Int
    /// What the segments hold (`PayloadKind`): unknown until a walk or a read by location decides it.
    let payloadKind = Atomic<UInt8>(PayloadKind.unknown)

    /// Whether `bytes` start with an Apple Encrypted Archive's magic (`AEA1`): `false` for fewer than 4 bytes.
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        PrologueHead.hasMagic(bytes)
    }

    /// The profile of the archive at `path`, read from its first bytes without any key: what it will need to open
    /// (a symmetric key, a password, a recipient's key, a signer), for an app to ask before it opens the archive.
    public static func profile(at path: FilePath) throws(AEAError) -> AEAProfile {
        let file = try open(path)
        defer { file.close() }
        return try profile(of: file)
    }

    /// ``profile(at:)`` for an archive the caller opened: a split one's parts.
    public static func profile(of file: InputFile) throws(AEAError) -> AEAProfile {
        try readHead(file).profile
    }

    /// Opens and verifies an archive.
    ///
    /// - Parameters:
    ///   - path: The `.aea` file.
    ///   - signingKey: Where the signing key comes from; by default the certificate chain in the archive,
    ///     evaluated as trusted.
    ///   - decryptionKey: The key or password for an encrypted profile (``AEAProfile``); `nil` for a signed one.
    /// - Throws: ``AEAError``: not an archive, an unsupported profile, a bad signature or MAC, a truncated file.
    public convenience init(path: FilePath, signingKey: AEASigningKey = .certificateChain, decryptionKey: AEADecryptionKey? = nil) throws(AEAError) {
        try self.init(file: Self.open(path), path: path, signingKey: signingKey, decryptionKey: decryptionKey)
    }

    /// ``init(path:signingKey:decryptionKey:)`` for an archive the caller opened (a split one's parts, `InputFile(parts:)`),
    /// named `path`. The archive's to close from here on, also when this throws.
    public init(file: InputFile, path: FilePath, signingKey: AEASigningKey = .certificateChain, decryptionKey: AEADecryptionKey? = nil) throws(AEAError) {
        // Closed by `close()`, or here if `init` throws.
        self.file = file
        self.path = path
        // What the derivations leave on the stack: once, after the last of them, or what failed.
        defer { eraseDeadStack() }
        do throws(AEAError) {
            let fileSize = file.count
            let prologue = try Self.readPrologue(file)
            self.prologue = prologue
            identifier = SHA256.hash(prologue.bytes.span.bytes)
            let encrypted = prologue.profile != .signed
            isEncrypted = encrypted

            // The signer first: its public key is part of the main key's derivation.
            if !prologue.profile.isSigned {
                // A key given explicitly for an unsigned archive would verify nothing: say so rather than succeed.
                switch signingKey {
                case .publicKey, .certificateChainTrusting:
                    throw AEAError.untrustedSigningKey("the archive isn't signed (profile \(prologue.profile.rawValue))")
                case .certificateChain, .untrustedCertificateChain:
                    break
                }
            }
            let signing = prologue.profile.isSigned ? try AEASignature.signer(prologue, signingKey) : nil
            var mainKey = try AEAKeys.mainKey(prologue, signingPublicKey: signing?.publicKey ?? [], decryptionKey: decryptionKey)
            // (What stays for the archive's life is each segment's own key.)
            defer { secureZero(&mainKey) }
            if let signing {
                try AEASignature.verify(prologue, signer: signing, mainKey: mainKey)
            }
            signer = signing

            var rootKey = AEAKeys.deriveDataKey(mainKey, KeyInfo("AEA_RHEK"))
            defer { secureZero(&rootKey) }
            let rootMAC = AEAKeys.mac(
                rootKey.mac,
                associatedData: prologue.firstClusterMAC, prologue.authData,
                data: prologue.rootHeaderBytes
            )
            guard AEAKeys.equal(rootMAC, prologue.rootHeaderMAC) else {
                // On an encrypted profile, a wrong key fails here first.
                throw encrypted ? AEAError.incorrectKey("root header") : AEAError.authenticationFailed("root header")
            }
            let root: AEARootHeader
            if encrypted {
                // Decrypted on the stack (its 48 bytes), the prologue's bytes left as stored.
                var rootBytes = InlineArray<48, UInt8>(repeating: 0)
                var rootSpan = rootBytes.mutableSpan
                var output = MutableRawSpan(mutating: &rootSpan)
                rootKey.crypt(prologue.rootHeaderBytes, into: &output)
                root = try AEARootHeader(parsing: rootBytes.span.bytes)
            } else {
                root = try AEARootHeader(parsing: prologue.rootHeaderBytes)
            }
            rootHeader = root
            guard root.containerSize == fileSize else {
                throw fileSize < root.containerSize ? AEAError.truncated : AEAError.invalidHeader("container size \(root.containerSize), file size \(fileSize)")
            }

            // Walk the clusters: each header's MAC is in the one before it (the prologue for the first).
            let checksumCount = root.checksum.byteCount
            // The per-segment tables at their final size, allocated once: the segments the root header promises, as
            // many as the file can hold (each takes at least a byte of data and its info and MAC in a header), so a
            // forged size can't reserve more than the file's size.
            let promised = (root.rawSize - 1) / root.segmentSize + 1
            let segmentCount = min(promised, fileSize / (8 + checksumCount + 32 + 1))
            var segments: [AEASegment] = []
            segments.reserveCapacity(segmentCount)
            // (Its own to clear, also when what follows throws.)
            let secrets = SegmentTable(capacity: segmentCount)
            var expectedMAC = Key32(repeating: 0)
            for index in 0..<32 {
                expectedMAC[index] = prologue.firstClusterMAC.byte(at: index)
            }
            var offset = prologue.byteCount
            var rawOffset = 0
            var cluster = 0
            var largest = 0
            let infoCount = root.segmentsPerCluster * (8 + checksumCount)
            var header = [UInt8](repeating: 0, count: root.clusterHeaderByteCount)
            while rawOffset < root.rawSize {
                guard offset + header.count <= fileSize else { throw AEAError.truncated }
                try Self.read(file, at: offset, into: &header)
                // The cluster key's HKDF extract and keyed HMAC, once for its header key and every segment's key.
                var derived = AEAKeys.derive(mainKey, KeyInfo("AEA_CK", index: UInt32(cluster)))
                var clusterKey = KeyExpander(derived)
                secureZero(&derived)
                defer { clusterKey.wipe() }
                var headerKey = AEAKeys.expandDataKey(clusterKey, KeyInfo("AEA_CHEK"))
                defer { secureZero(&headerKey) }
                do {
                    let headerSpan = header.span.bytes
                    let nextMAC = headerSpan.extracting(infoCount..<(infoCount + 32))
                    let macs = headerSpan.extracting((infoCount + 32)..<headerSpan.byteCount)
                    let mac = AEAKeys.mac(headerKey.mac, associatedData: nextMAC, macs, data: headerSpan.extracting(0..<infoCount))
                    guard AEAKeys.equal(expectedMAC, mac.span.bytes) else {
                        throw AEAError.authenticationFailed("cluster \(cluster) header")
                    }
                }
                offset += header.count
                // The segment infos, decrypted in place on encrypted profiles (MACed as stored); the MACs after them
                // stay as stored.
                if encrypted {
                    var span = header.mutableSpan
                    var bytes = MutableRawSpan(mutating: &span)
                    var infoBytes = bytes._mutatingExtracting(0..<infoCount)
                    headerKey.crypt(&infoBytes)
                }
                let headerSpan = header.span.bytes
                let macs = headerSpan.extracting((infoCount + 32)..<headerSpan.byteCount)
                var reader = AlignedBytesReader(headerSpan.extracting(0..<infoCount))
                for index in 0..<root.segmentsPerCluster where rawOffset < root.rawSize {
                    // The infos are exactly `segmentsPerCluster` entries (the header's size comes from them): these
                    // reads fail only on a bug.
                    let sizes: SegmentSizes, checksum: RawSpan
                    do throws(BytesError) {
                        sizes = try reader.read(SegmentSizes.self)
                        checksum = try reader.read(byteCount: checksumCount)
                    } catch {
                        throw AEAError.invalidHeader("cluster \(cluster) segment \(index) info: \(error)")
                    }
                    let raw = sizes.raw, compressed = sizes.stored
                    guard raw > 0, raw <= root.segmentSize, compressed > 0, compressed <= raw + raw / 16 + 4096,
                          rawOffset + raw <= root.rawSize, offset + compressed <= fileSize
                    else { throw AEAError.invalidHeader("segment \(segments.count) sizes") }
                    segments.append(AEASegment(
                        index: segments.count, cluster: cluster, indexInCluster: index, fileOffset: offset,
                        compressedSize: compressed, rawOffset: rawOffset, rawSize: raw
                    ))
                    var key = AEAKeys.expandDataKey(clusterKey, KeyInfo("AEA_SK", index: UInt32(index)))
                    defer { secureZero(&key) }
                    secrets.append(SegmentSecrets(
                        key: key,
                        mac: macs.extracting((index * 32)..<(index * 32 + 32)), checksum: checksum
                    ))
                    // Read buffers hold compressed segments only: a stored one (its sizes equal) goes to its output.
                    if compressed != raw { largest = max(largest, compressed) }
                    offset += compressed
                    rawOffset += raw
                }
                for index in 0..<32 {
                    expectedMAC[index] = header[infoCount + index]
                }
                cluster += 1
            }

            // What follows the last segment is padding, MACed with the padding key into the last header's
            // next-cluster slot.
            if offset < fileSize {
                let padding = try Self.read(file, at: offset, count: fileSize - offset)
                var derived = AEAKeys.derive(mainKey, KeyInfo("AEA_PAK"))
                var hmac = HMAC<SHA256>(key: derived.span.bytes)
                secureZero(&derived)
                defer { hmac.wipe() }
                hmac.update(padding.span.bytes)
                let mac = AEAKeys.finalize(&hmac)
                guard AEAKeys.equal(expectedMAC, mac.span.bytes) else {
                    throw AEAError.authenticationFailed("padding")
                }
            }
            self.segments = segments
            segmentSecrets = secrets
            largestCompressedSegment = largest
        } catch {
            file.close()
            throw error
        }
    }

    /// Closes the archive's file: the end of reading it. Call it once the last extraction or decryption from it
    /// returns; reads after it fail (`EBADF`). An archive destroyed without it still closes the file, but Disk's
    /// descriptor audit counts that as a lifetime bug (tests require none). Safe to call more than once.
    public func close() {
        file.close()
    }

    /// Opens and verifies an archive.
    public convenience init(url: URL, signingKey: AEASigningKey = .certificateChain, decryptionKey: AEADecryptionKey? = nil) throws(AEAError) {
        try self.init(path: FilePath(url.path(percentEncoded: false)), signingKey: signingKey, decryptionKey: decryptionKey)
    }

    // MARK: Reading

    // Every file NativeAEA reads goes through Disk's `InputFile` (positioned reads, EINTR retried); these give its
    // errors NativeAEA's: `open`/`read` failures as `.disk(.system("open", path: PATH, errno))`, a file that ends early
    // as `.truncated`.

    /// Opens `path` for reading.
    static func open(_ path: FilePath) throws(AEAError) -> InputFile {
        try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in try InputFile(path) }
    }

    /// The prologue: its fixed part read onto the stack, then the whole of it into one buffer its fields are ranges
    /// of.
    static func readPrologue(_ file: InputFile) throws(AEAError) -> AEAPrologue {
        let head = try readHead(file)
        // The auth data's size is a u32 from the file: no allocation past what the file holds.
        guard head.prologueByteCount <= file.count else { throw .truncated }
        let bytes = try read(file, at: 0, count: head.prologueByteCount)
        return try AEAPrologue(head, parsing: bytes)
    }

    /// The prologue's fixed part, read onto the stack and decoded.
    static func readHead(_ file: InputFile) throws(AEAError) -> AEAPrologue.Head {
        guard file.count >= AEAPrologue.fixedByteCount else { throw .notAnAEAFile }
        var fixed = InlineArray<12, UInt8>(repeating: 0)
        var span = fixed.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in try file.read(at: 0, into: &bytes) }
        return try AEAPrologue.Head(parsing: fixed.span.bytes)
    }

    /// `count` bytes from `offset`, checked against the file's size before anything is allocated.
    static func read(_ file: InputFile, at offset: Int, count: Int) throws(AEAError) -> [UInt8] {
        try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in try file.read(at: offset, count: count) }
    }

    /// Fills `buffer` from `offset`, with as many positioned reads as it takes.
    static func read(_ file: InputFile, at offset: Int, into buffer: inout [UInt8]) throws(AEAError) {
        var span = buffer.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in try file.read(at: offset, into: &bytes) }
    }

    /// Fills `buffer` from `offset` with positioned reads: a pool's buffer, read into in place.
    ///
    /// - Precondition: `buffer` is valid for writes for the call's duration.
    static func readFully(_ file: InputFile, at offset: Int, into buffer: UnsafeMutableRawBufferPointer) throws(AEAError) {
        try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in
            // Unsafe: the caller's buffer to `InputFile`'s raw read. Safe: valid for writes for this call (the
            // precondition).
            try unsafe file.read(at: offset, into: buffer)
        }
    }

    // MARK: Segments

    /// Whether `checksum` is the one recorded for `segment` (compared in constant time).
    func checksumMatches(_ segment: Int, _ checksum: RawSpan) -> Bool {
        let count = rootHeader.checksum.byteCount
        let recorded = segmentSecrets[segment].checksum // Bound to a local, so its span lives for the comparison.
        return checksum.byteCount == count && constantTimeEquals(recorded.span.bytes.extracting(0..<count), checksum)
    }

    /// Whether `mac` is the one recorded for `segment` (compared in constant time).
    func macMatches(_ segment: Int, _ mac: Key32) -> Bool {
        let recorded = segmentSecrets[segment].mac // Bound to a local, so its span lives for the comparison.
        return AEAKeys.equal(mac, recorded.span.bytes)
    }
}

/// An archive's segments' keys, by segment: filled as it's opened, cleared when it goes, or when opening it fails halfway.
package final class SegmentTable: @unchecked Sendable {
    // @unchecked: `secrets` is changed only by `append`, before the archive it's made for is anyone's, and by `deinit`, when there's no
    // other reference.
    private var secrets: [SegmentSecrets] = []

    /// Room for `capacity` segments.
    package init(capacity: Int) { secrets.reserveCapacity(capacity) }

    deinit { secureZero(&secrets) }

    package func append(_ segment: SegmentSecrets) {
        if secrets.count == secrets.capacity {
            // More segments than the root header promised (each may be smaller than the segment size). Moved here, not by the array:
            // that would leave the keys in the memory it frees.
            var grown: [SegmentSecrets] = []
            grown.reserveCapacity(max(secrets.count * 2, 4))
            grown.append(contentsOf: secrets)
            secureZero(&secrets)
            secrets = grown
        }
        secrets.append(segment)
    }

    package subscript(segment: Int) -> SegmentSecrets { secrets[segment] }
}

/// A segment's keys and what its bytes must match, kept together: an archive's one table for all three.
package struct SegmentSecrets: BitwiseCopyable, Sendable {
    package var key: DataKey
    /// The MAC stored in its cluster's header.
    var mac: Key32
    /// Its checksum, in the first `rootHeader.checksum.byteCount` bytes (at most 32: SHA-256's).
    var checksum: InlineArray<32, UInt8>

    package init(key: DataKey, mac: RawSpan, checksum: RawSpan) {
        self.key = key
        self.mac = Key32(repeating: 0)
        self.checksum = InlineArray(repeating: 0)
        for index in 0..<32 {
            self.mac[index] = mac.byte(at: index)
        }
        for index in 0..<checksum.byteCount {
            self.checksum[index] = checksum.byte(at: index)
        }
    }
}
