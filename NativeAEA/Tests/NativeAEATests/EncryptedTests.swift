import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeAEA
import Testing

/// The encrypted profiles (1–5), on archives Apple's `aea` makes at test time: decrypted to a file and compared
/// with the input, partial ranges, wrong keys, and extraction from an encrypted Apple Archive.
@Suite(.diskLifetimes) struct EncryptedTests {
    /// Keys for every profile: a symmetric key, a recipient key pair (SEC1 PEM, as `aea` reads them), a password.
    struct Keys {
        let symmetric: [UInt8]
        let recipientPrivate: URL
        let recipientPublic: URL
        let password = "correct horse battery staple"
        let signing: SigningKeys

        init(in directory: TemporaryDirectory) throws {
            symmetric = testBytes(32, seed: 4242, compressible: false)
            signing = try SigningKeys(in: directory)
            recipientPrivate = directory.path("recipient.pem")
            recipientPublic = directory.path("recipient.pub.pem")
            // As for signing keys: `aea` rejects a scalar whose DER shortens.
            for _ in 0..<20 {
                try ExternalTool.run("/usr/bin/openssl", ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", recipientPrivate.path])
                let text = try String(decoding: ExternalTool.output("/usr/bin/openssl", ["ec", "-in", recipientPrivate.path, "-text", "-noout"]), as: UTF8.self)
                if !text.contains("priv:\n    00:") { break }
            }
            try ExternalTool.run("/usr/bin/openssl", ["ec", "-in", recipientPrivate.path, "-pubout", "-out", recipientPublic.path])
        }

        var hex: String { symmetric.map { String(format: "%02x", $0) }.joined() }

        /// `aea encrypt` arguments for a profile's keys.
        func encryptArguments(_ profile: Int) -> [String] {
            switch profile {
            case 1: ["-key-value", "hex:\(hex)"]
            case 2: ["-key-value", "hex:\(hex)", "-sign-priv", signing.privateKey.path]
            case 3: ["-recipient-pub", recipientPublic.path]
            case 4: ["-recipient-pub", recipientPublic.path, "-sign-priv", signing.privateKey.path]
            case 0: ["-sign-priv", signing.privateKey.path]
            default: ["-password-value", password]
            }
        }

        func decryptionKey(_ profile: Int) throws -> AEADecryptionKey {
            switch profile {
            case 1, 2: .symmetric(SecretBytes(copying: symmetric.span.bytes))
            case 3, 4: try AEADecryptionKey.recipientPrivateKey(contentsOf: recipientPrivate)
            default: .password(text: password)
            }
        }
    }

    private func encrypt(_ input: URL, profile: Int, keys: Keys, in directory: TemporaryDirectory, compression: String = "lzfse", blockSize: String = "64k") throws -> URL {
        let output = directory.path("\(input.lastPathComponent)-p\(profile)-\(compression).aea")
        try ExternalTool.run("/usr/bin/aea", ["encrypt", "-profile", String(profile), "-i", input.path, "-o", output.path, "-a", compression, "-b", blockSize]
            + keys.encryptArguments(profile))
        return output
    }

    @Test(.systemTools("aea"), arguments: [1, 2, 3, 4, 5])
    func decryptsEveryProfile(_ profile: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try Keys(in: directory)
        // Compressible and not, over several segments, and a size that ends mid-segment.
        let contents = testBytes(300_001, seed: 1, compressible: true) + testBytes(200_000, seed: 2, compressible: false)
        let input = directory.path("contents.bin")
        try Data(contents).write(to: input)
        for compression in ["lzfse", "copy"] {
            let url = try encrypt(input, profile: profile, keys: keys, in: directory, compression: compression)
            let key = try keys.decryptionKey(profile)
            let givenKey = try AEASigningKey.publicKey(contentsOf: keys.signing.publicKey)
            let signed = [2, 4].contains(profile)
            if !signed {
                // A key given for an unsigned archive would verify nothing: an error, not silence.
                #expect(throws: AEAError.self) { _ = try AEAArchive(url: url, signingKey: givenKey, decryptionKey: key) }
            }
            let archive = try AEAArchive(url: url, signingKey: signed ? givenKey : .certificateChain, decryptionKey: key)
            defer { archive.close() }
            #expect(archive.isEncrypted)
            #expect(archive.prologue.profile.rawValue == profile)
            // Read buffers are sized for the compressed segments only (the incompressible half is stored).
            #expect(archive.largestCompressedSegment == archive.segments.filter { !$0.isStored }.map(\.compressedSize).max() ?? 0)
            #expect((archive.signer != nil) == [2, 4].contains(profile))
            // The identifier is what `aea id` prints.
            let id = try String(decoding: ExternalTool.output("/usr/bin/aea", ["id", "-i", url.path]), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let identifier = archive.identifier
            #expect(String(hexadecimal: identifier.span.bytes) == id)

            let output = directory.path("out-p\(profile)-\(compression).bin")
            for threads in [1, 4] {
                var options = AEAReadOptions()
                options.decodeThreads = threads
                let statistics = try await archive.decrypt(to: FilePath(output.path), overwrite: true, options: options)
                #expect(try Array(Data(contentsOf: output)) == contents, "\(compression), \(threads)")
                #expect(statistics.unreleasedBuffers == 0)
            }
            // Ranges: inside one segment, across segments, to the end, empty.
            for range in [10..<20, 65_000..<140_000, 450_000..<500_001, 7..<7] {
                try await archive.decrypt(to: FilePath(output.path), range: range, overwrite: true)
                #expect(try Array(Data(contentsOf: output)) == Array(contents[range]), "\(range)")
            }
        }
    }

    /// Segments stored as is (`-a copy`) are read straight into their output buffers, then MACed, decrypted in place,
    /// and checked there: signed (profile 0) and encrypted (1), from positioned reads and from a mapping. Damage in a
    /// stored segment is caught by its MAC, or without MACs by its checksum.
    @Test(.systemTools("aea"), arguments: [0, 1])
    func decodesStoredSegments(_ profile: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try Keys(in: directory)
        let contents = testBytes(300_001, seed: 5, compressible: true)
        let input = directory.path("contents.bin")
        try Data(contents).write(to: input)
        let url = directory.path("stored-p\(profile).aea")
        try ExternalTool.run("/usr/bin/aea", ["encrypt", "-profile", String(profile), "-i", input.path, "-o", url.path, "-a", "copy", "-b", "64k", "-checksum", "sha256"]
            + keys.encryptArguments(profile))
        let signingKey: AEASigningKey = profile == 0 ? try keys.signing.signingKey : .certificateChain
        let key: AEADecryptionKey? = profile == 0 ? nil : try keys.decryptionKey(profile)
        let archive = try AEAArchive(url: url, signingKey: signingKey, decryptionKey: key)
        defer { archive.close() }
        #expect(archive.segments.count == 5)
        let allStored = archive.segments.allSatisfy(\.isStored)
        #expect(allStored)
        // Stored segments are read into their output buffers: none needs a read buffer (it was sized 64 KiB for them).
        #expect(archive.largestCompressedSegment == 0)
        let output = directory.path("out.bin")
        for input in SegmentInput.allCases {
            var options = AEAReadOptions()
            options.input = input
            options.decodeThreads = 3
            let statistics = try await archive.decrypt(to: FilePath(output.path), overwrite: true, options: options)
            #expect(try Array(Data(contentsOf: output)) == contents, "\(input)")
            #expect(statistics.unreleasedBuffers == 0)
        }

        var bytes = try Data(contentsOf: url)
        bytes[archive.segments[2].fileOffset + 10] ^= 0x40
        let damagedURL = directory.path("damaged-p\(profile).aea")
        try bytes.write(to: damagedURL)
        let damaged = try AEAArchive(url: damagedURL, signingKey: signingKey, decryptionKey: key)
        defer { damaged.close() }
        // Decoders write their segments in any order: a failure leaves the file holding what comes before the failing
        // segment, as a writer in order would (segments 3 and 4, written meanwhile, cut off), whole or a range of it.
        let failing = damaged.segments[2].rawOffset
        for input in SegmentInput.allCases {
            var options = AEAReadOptions()
            options.input = input
            await #expect(throws: AEAError.authenticationFailed("segment 2"), "\(input)") {
                _ = try await damaged.decrypt(to: FilePath(output.path), overwrite: true, options: options)
            }
            #expect(try Array(Data(contentsOf: output)) == Array(contents[..<failing]), "\(input)")
            await #expect(throws: AEAError.authenticationFailed("segment 2"), "\(input)") {
                _ = try await damaged.decrypt(to: FilePath(output.path), range: 70_000..<300_001, overwrite: true, options: options)
            }
            #expect(try Array(Data(contentsOf: output)) == Array(contents[70_000..<failing]), "\(input)")
            options.verifyMACs = false
            await #expect(throws: AEAError.checksumMismatch(segment: 2), "\(input)") {
                _ = try await damaged.decrypt(to: FilePath(output.path), overwrite: true, options: options)
            }
            #expect(try Array(Data(contentsOf: output)) == Array(contents[..<failing]), "\(input)")
        }
    }

    /// Authenticating without decoding (signed profile 0 and encrypted profile 2): every segment's MAC over its stored
    /// bytes, read or mapped, with one task or several, two segments a claim hashed together a MiB of each at a time
    /// (0, two MiB, with 1, under one; 2, under one, with 3, over one) and the last, 4, alone. A tampered segment fails
    /// as `segment N`, wherever it is in its claim and in its last chunk; with two, always the lower one (as a check in
    /// order would report), though the higher one, stored in far fewer bytes, is usually found first. A cancelled task
    /// throws the cancellation.
    @Test(.systemTools("aea"), arguments: [0, 2])
    func authenticatesWithoutDecoding(_ profile: Int) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try Keys(in: directory)
        // Segments of 2 MiB: 0 random, stored; 1 and 2 mostly compressible, compressed to a fraction; 3 random but for
        // its first 8 KiB, over a MiB stored; 4 compressible, shorter.
        let contents = testBytes(2_200_000, seed: 9, compressible: false) + testBytes(4_100_000, seed: 8, compressible: true)
            + testBytes(2_100_000, seed: 7, compressible: false) + testBytes(1_800_001, seed: 6, compressible: true)
        let input = directory.path("contents.bin")
        try Data(contents).write(to: input)
        let url = try encrypt(input, profile: profile, keys: keys, in: directory, blockSize: "2m")
        let signingKey = try keys.signing.signingKey
        let key: AEADecryptionKey? = profile == 0 ? nil : try keys.decryptionKey(profile)
        let archive = try AEAArchive(url: url, signingKey: signingKey, decryptionKey: key)
        defer { archive.close() }
        let sizes = archive.segments.map(\.compressedSize)
        #expect(sizes.count == 5 && archive.segments[0].isStored, "\(sizes)")
        #expect(sizes.count == 5 && sizes[1] < 1 << 20 && sizes[2] < 1 << 20 && sizes[3] > 1 << 20 && sizes[4] < sizes[0] / 2, "\(sizes)")
        for input in SegmentInput.allCases {
            for threads in [1, 2, 4] {
                var options = AEAReadOptions()
                options.input = input
                options.decodeThreads = threads
                let statistics = try await archive.authenticate(options: options)
                #expect(statistics.fileBytes == archive.segments.reduce(0) { $0 + $1.compressedSize }, "\(input), \(threads)")
            }
        }

        // One segment tampered, in its last byte (3's in the chunk it's hashed alone): the first of a claim, the second,
        // or the last one alone; two: the lower one reported, in one claim or two, segment 0 (the largest) against a
        // small one found first.
        let original = try Data(contentsOf: url)
        for (tamperedSegments, segment) in [([2], 2), ([3], 3), ([4], 4), ([0, 4], 0), ([2, 3], 2), ([1, 4], 1), ([3, 4], 3)] {
            var bytes = original
            for tamperedSegment in tamperedSegments {
                let stored = archive.segments[tamperedSegment]
                bytes[stored.fileOffset + stored.compressedSize - 1] ^= 0x01
            }
            let path = directory.path("tampered-\(tamperedSegments.map(String.init).joined(separator: "-")).aea")
            try bytes.write(to: path)
            let tampered = try AEAArchive(url: path, signingKey: signingKey, decryptionKey: key)
            defer { tampered.close() }
            for input in SegmentInput.allCases {
                for threads in [1, 2, 3, 4] {
                    var options = AEAReadOptions()
                    options.input = input
                    options.decodeThreads = threads
                    await #expect(throws: AEAError.authenticationFailed("segment \(segment)"), "\(input), \(threads)") {
                        _ = try await tampered.authenticate(options: options)
                    }
                }
            }
        }

        let cancelled = await Task { () -> AEAError? in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(AEAError) {
                _ = try await archive.authenticate()
                return nil
            } catch {
                return error
            }
        }.value
        #expect(cancelled == .cancelled)
    }

    /// Few segments (three whole chunks of 1 MiB, stored, and a short one), with fewer, as many, and more threads than
    /// segments (alone on a task each, or in pairs): each segment tampered in its first chunk's bytes, its last byte,
    /// and two equal ones swapped or one copied over the next (each MAC has its own key: the first of them fails).
    @Test(.systemTools("aea")) func authenticatesFewSegments() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try Keys(in: directory)
        let input = directory.path("contents.bin")
        try Data(testBytes((3 << 20) + 777, seed: 21, compressible: false)).write(to: input)
        let url = try encrypt(input, profile: 0, keys: keys, in: directory, blockSize: "1m")
        let signingKey = try keys.signing.signingKey
        let original = try Data(contentsOf: url)
        let reference = try AEAArchive(url: url, signingKey: signingKey)
        let segments = reference.segments
        reference.close()
        #expect(segments.count == 4 && segments[0].compressedSize == 1 << 20 && segments[1].compressedSize == 1 << 20)
        func range(_ segment: Int) -> Range<Int> { segments[segment].fileOffset..<(segments[segment].fileOffset + segments[segment].compressedSize) }
        var cases: [(String, Data, Int?)] = [("clean", original, nil)]
        for segment in segments.indices {
            for offset in [0, 9, segments[segment].compressedSize - 1] {
                var bytes = original
                bytes[segments[segment].fileOffset + offset] ^= 0x80
                cases.append(("\(segment)+\(offset)", bytes, segment))
            }
        }
        var swapped = original, copied = original
        swapped.replaceSubrange(range(0), with: original[range(1)])
        swapped.replaceSubrange(range(1), with: original[range(0)])
        copied.replaceSubrange(range(2), with: original[range(1)])
        cases += [("swapped", swapped, 0), ("copied", copied, 2)]
        for (name, bytes, failing) in cases {
            let path = directory.path("few-\(name).aea")
            try bytes.write(to: path)
            let archive = try AEAArchive(url: path, signingKey: signingKey)
            defer { archive.close() }
            for input in SegmentInput.allCases {
                for threads in [1, 2, 3, 4, 8] {
                    var options = AEAReadOptions()
                    options.input = input
                    options.decodeThreads = threads
                    if let failing {
                        await #expect(throws: AEAError.authenticationFailed("segment \(failing)"), "\(name), \(input), \(threads)") {
                            _ = try await archive.authenticate(options: options)
                        }
                    } else {
                        #expect(try await archive.authenticate(options: options).fileBytes == segments.reduce(0) { $0 + $1.compressedSize })
                    }
                }
            }
        }
    }

    /// Reads that fail (the file cut short after the archive opened) fail the check, whichever of a claim's two segments
    /// the cut is in; a tampered segment below the cut is the one reported, and one above it never is.
    @Test(.systemTools("aea")) func authenticationReportsReadFailures() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try Keys(in: directory)
        let input = directory.path("contents.bin")
        try Data(testBytes((6 << 20) + 4321, seed: 22, compressible: false)).write(to: input)
        let url = try encrypt(input, profile: 0, keys: keys, in: directory, blockSize: "1m")
        let signingKey = try keys.signing.signingKey
        let original = try Data(contentsOf: url)
        let reference = try AEAArchive(url: url, signingKey: signingKey)
        let segments = reference.segments
        reference.close()
        #expect(segments.count == 7)
        let cuts: [(segment: Int, within: Int, tampered: Int?)] = [
            (3, 500, nil), (3, 500, 2), (2, 500, 3), (2, 500, 1), (5, 0, 1), (6, 10, nil), (6, 10, 5), (1, (1 << 20) - 1, 0), (0, 5, nil), (3, 500, 4),
        ]
        for (index, cut) in cuts.enumerated() {
            for threads in [1, 2, 4, 8] {
                var bytes = original
                if let tampered = cut.tampered { bytes[segments[tampered].fileOffset + 9] ^= 1 }
                let path = directory.path("cut-\(index)-\(threads).aea")
                try bytes.write(to: path)
                let archive = try AEAArchive(url: path, signingKey: signingKey)
                defer { archive.close() }
                #expect(truncate(path.path, off_t(segments[cut.segment].fileOffset + cut.within)) == 0)
                var options = AEAReadOptions()
                options.input = .read
                options.decodeThreads = threads
                var failure: AEAError?
                do throws(AEAError) {
                    _ = try await archive.authenticate(options: options)
                } catch {
                    failure = error
                }
                #expect(failure != nil, "\(cut), \(threads)")
                if let tampered = cut.tampered {
                    let reported = failure == .authenticationFailed("segment \(tampered)")
                    #expect(reported == (tampered < cut.segment), "\(cut), \(threads): \(String(describing: failure))")
                }
            }
        }
    }

    /// `-key-value` text: hex, `hex:`, and `base64:` (BytesBase64's strict decoder) give the same key, around
    /// whitespace. Base64 that Foundation took but isn't canonical (nonzero unused bits in the last character) is
    /// rejected now; unpadded Base64 is rejected, as Foundation rejected it.
    @Test func symmetricKeyText() throws {
        let key = testBytes(32, seed: 77, compressible: false)
        let hex = key.map { String(format: "%02x", $0) }.joined()
        let base64 = Data(key).base64EncodedString()
        for text in [hex, "hex:\(hex)", "base64:\(base64)", " base64:\(base64)\n"] {
            guard case let .symmetric(decoded) = try AEADecryptionKey.symmetric(text: text) else {
                Issue.record("not a symmetric key: \(text)")
                continue
            }
            #expect(decoded == SecretBytes(copying: key.span.bytes), "\(text)")
        }
        // 32 bytes: 43 characters and one "=", the last character's low 2 bits unused. Setting one: Foundation
        // decodes it to the same key, BytesBase64 rejects it.
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        var characters = Array(base64)
        characters[42] = try alphabet[#require(alphabet.firstIndex(of: characters[42])) + 1]
        let nonCanonical = String(characters)
        #expect(Data(base64Encoded: nonCanonical).map(Array.init) == key)
        #expect(throws: AEAError.self) { _ = try AEADecryptionKey.symmetric(text: "base64:\(nonCanonical)") }
        #expect(throws: AEAError.self) { _ = try AEADecryptionKey.symmetric(text: "base64:\(base64.dropLast())") }
    }

    /// A recipient's private key as text (what an app's field or a key file read as text holds): SEC1 and PKCS #8 PEMs,
    /// with their line breaks, as spaces, or gone, and the scalar in hex, `hex:`, and `base64:`, each opening profiles 3
    /// and 4. Malformed text is `missingKey` at parsing; a valid key that isn't the recipient's is `incorrectKey` at
    /// opening, what an app asks again on.
    @Test(.systemTools("aea")) func recipientPrivateKeyText() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try Keys(in: directory)
        let contents = testBytes(100_001, seed: 11, compressible: true)
        let input = directory.path("contents.bin")
        try Data(contents).write(to: input)
        let sec1 = try String(contentsOf: keys.recipientPrivate, encoding: .utf8)
        let pkcs8 = try String(decoding: ExternalTool.output("/usr/bin/openssl", ["pkcs8", "-topk8", "-nocrypt", "-in", keys.recipientPrivate.path]), as: UTF8.self)
        #expect(pkcs8.hasPrefix("-----BEGIN PRIVATE KEY-----"))
        let scalar = try P256.PrivateKey(pemRepresentation: sec1).rawRepresentation
        let hex = scalar.map { String(format: "%02x", $0) }.joined()
        let texts = [
            sec1, pkcs8, sec1.replacing("\n", with: " "), pkcs8.replacing("\n", with: " "), sec1.replacing("\n", with: ""),
            "  \(sec1)\n\n", hex, "hex:\(hex)", "base64:\(Data(scalar).base64EncodedString())",
        ]
        let signer = try AEASigningKey.publicKey(contentsOf: keys.signing.publicKey)
        for profile in [3, 4] {
            let url = try encrypt(input, profile: profile, keys: keys, in: directory)
            let signingKey: AEASigningKey = profile == 4 ? signer : .certificateChain
            for text in texts {
                let key = try AEADecryptionKey.recipientPrivateKey(text: text)
                guard case let .recipientPrivateKey(secret) = key else { Issue.record("not a recipient key: \(text)"); continue }
                #expect(secret.withBytes { $0.byteCount } == 32)
                let archive = try AEAArchive(url: url, signingKey: signingKey, decryptionKey: key)
                defer { archive.close() }
                let output = directory.path("out.bin")
                try await archive.decrypt(to: FilePath(output.path), overwrite: true)
                #expect(try Array(Data(contentsOf: output)) == contents, "p\(profile): \(text)")
            }
            // Another valid key: the root header's MAC fails (profile 4: the encrypted signature's first).
            let wrong = try AEADecryptionKey.recipientPrivateKey(text: P256.PrivateKey().pemRepresentation)
            let refused = #expect(throws: AEAError.self) { _ = try AEAArchive(url: url, signingKey: signingKey, decryptionKey: wrong) }
            guard case .incorrectKey? = refused else { Issue.record("p\(profile): \(String(describing: refused))"); continue }
        }
        // Malformed: not a PEM or a scalar, a damaged PEM, a short or out-of-range scalar, a public key.
        let damaged = sec1.replacing("M", with: "*")
        let order = "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"
        let publicPEM = try String(contentsOf: keys.recipientPublic, encoding: .utf8)
        for text in ["", "nonsense", damaged, String(hex.dropLast(2)), order, String(repeating: "0", count: 64), publicPEM] {
            let error = #expect(throws: AEAError.self) { _ = try AEADecryptionKey.recipientPrivateKey(text: text) }
            guard case .missingKey? = error else { Issue.record("\(text): \(String(describing: error))"); continue }
        }
    }

    @Test(.systemTools("aea"), arguments: [1, 3, 5])
    func rejectsWrongKeys(_ profile: Int) throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try Keys(in: directory)
        let input = directory.path("contents.bin")
        try Data(testBytes(10_000, seed: 3, compressible: true)).write(to: input)
        let url = try encrypt(input, profile: profile, keys: keys, in: directory)
        #expect(throws: AEAError.self) { _ = try AEAArchive(url: url) }
        let wrong: AEADecryptionKey = switch profile {
        case 1: .symmetric(SecretBytes(copying: [UInt8](repeating: 1, count: 32).span.bytes))
        case 3: .recipientPrivateKey(SecretBytes(copying: Array(testBytes(32, seed: 9, compressible: false)).span.bytes))
        default: .password(text: "wrong")
        }
        if profile == 3 {
            // Random bytes needn't be a P-256 scalar: a key that doesn't parse fails before any MAC.
            #expect(throws: AEAError.self) { _ = try AEAArchive(url: url, decryptionKey: wrong) }
        } else {
            // What an app asks for the key again on: its own case, not a message to match.
            #expect(throws: AEAError.incorrectKey("root header")) { _ = try AEAArchive(url: url, decryptionKey: wrong) }
        }
    }

    @Test(.systemTools("aea")) func extractsAnEncryptedAppleArchive() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keys = try Keys(in: directory)
        var writer = ArchiveStreamWriter()
        var files: [String: [UInt8]] = [:]
        writer.directory("")
        writer.directory("dir")
        for (index, size) in [0, 10, 70_000, 300_000].enumerated() {
            let bytes = testBytes(size, seed: UInt64(index), compressible: index % 2 == 0)
            writer.file("dir/f\(index)", bytes, diskCompression: 14, flags: 0x20)
            files["dir/f\(index)"] = bytes
        }
        let stream = directory.path("tree.aar")
        try writer.write(to: stream)
        let url = try encrypt(stream, profile: 1, keys: keys, in: directory, compression: "lzma")
        let destination = directory.path("out")
        let opened = try AEAArchive(url: url, decryptionKey: .symmetric(SecretBytes(copying: keys.symmetric.span.bytes)))
        defer { opened.close() }
        let statistics = try await opened.extract(to: FilePath(destination.path))
        #expect(statistics.unreleasedBuffers == 0)
        for (path, bytes) in files {
            #expect(try Array(Data(contentsOf: destination.appending(path: path))) == bytes, "\(path)")
        }
    }
}
