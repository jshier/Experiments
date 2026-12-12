import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import Native7z
import System
import Testing

/// Archives that are damaged or made to hurt: cut short, flipped, and headers built by hand with loops, counts, and
/// sizes past what they hold. Each must fail with an error (never trap, hang, or allocate what it claims).
@Suite(.diskLifetimes)
struct HostileTests {
    // MARK: A header writer

    /// 7z's variable-length number, in the fewest bytes.
    static func number(_ value: UInt64) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.append(value, as: .sevenZip)
        return bytes
    }

    static func little32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(8 * $0)) } }
    static func little64(_ value: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * $0)) } }

    /// An archive: the signature header, `packed`, then `header`, with every CRC right.
    static func archive(packed: [UInt8], header: [UInt8]) -> [UInt8] {
        let start = little64(UInt64(packed.count)) + little64(UInt64(header.count)) + little32(CRC32.checksum(header.span.bytes))
        return [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 4] + little32(CRC32.checksum(start.span.bytes)) + start + packed + header
    }

    /// A plain header with one folder of `coders` (each `(id, inputs)`), its bindings and packed inputs, one pack
    /// stream of `packSize`, the coders' unpack sizes, and one file.
    static func header(
        coders: [(id: [UInt8], inputs: Int)], bindings: [(input: UInt64, coder: UInt64)], packedInputs: [UInt64], packSize: UInt64,
        unpackSizes: [UInt64], files: UInt64 = 1, folders: UInt64 = 1
    ) -> [UInt8] {
        var bytes: [UInt8] = [0x01, 0x04]
        // Pack info: position 0, one stream.
        bytes += [0x06] + number(0) + number(1) + [0x09] + number(packSize) + [0x00]
        // Unpack info.
        bytes += [0x07, 0x0B] + number(folders) + [0x00]
        bytes += number(UInt64(coders.count))
        for coder in coders {
            if coder.inputs == 1 {
                bytes += [UInt8(coder.id.count)] + coder.id
            } else {
                bytes += [UInt8(coder.id.count) | 0x10] + coder.id + number(UInt64(coder.inputs)) + number(1)
            }
        }
        for binding in bindings {
            bytes += number(binding.input) + number(binding.coder)
        }
        if packedInputs.count > 1 {
            for input in packedInputs {
                bytes += number(input)
            }
        }
        bytes += [0x0C]
        for size in unpackSizes {
            bytes += number(size)
        }
        bytes += [0x00, 0x00]
        // Files info: the names only.
        bytes += [0x05] + number(files)
        var names: [UInt8] = [0x00]
        for index in 0..<min(files, 16) {
            names += Array("f\(index)".utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }) + [0, 0]
        }
        bytes += [0x11] + number(UInt64(names.count)) + names + [0x00, 0x00]
        return bytes
    }

    /// Writes `bytes` as an archive and opens it, then extracts it (if it opens): the error, if any.
    static func attempt(_ bytes: [UInt8], in directory: TemporaryDirectory, name: String = "hostile.7z") async -> SevenZipError? {
        let url = directory.path(name)
        try? Data(bytes).write(to: url)
        do throws(SevenZipError) {
            let archive = try SevenZipArchive(path: FilePath(url.path(percentEncoded: false)))
            _ = try await archive.verify()
            let output = directory.path("\(name)-out")
            var options = SevenZipExtractionOptions()
            options.existingItems = .replace
            _ = try await archive.extract(to: FilePath(output.path(percentEncoded: false)), options: options)
            return nil
        } catch {
            return error
        }
    }

    // MARK: Hand-made headers

    @Test
    func aValidHandMadeArchiveExtracts() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let payload = Array("hand made\n".utf8)
        let bytes = Self.archive(
            packed: payload,
            header: Self.header(coders: [([0x00], 1)], bindings: [], packedInputs: [0], packSize: UInt64(payload.count), unpackSizes: [UInt64(payload.count)])
        )
        #expect(await Self.attempt(bytes, in: directory) == nil)
        let written = try Data(contentsOf: directory.path("hostile.7z-out/f0"))
        #expect(Array(written) == payload)
    }

    @Test
    func bindingLoopsAreRefused() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        // A folder has a binding fewer than its coders, so a loop always leaves coders the output can't reach: coders 0
        // and 1 feed each other, and coder 2 (the output) reads the pack stream.
        let loop = Self.header(
            coders: [([0x00], 1), ([0x00], 1), ([0x00], 1)], bindings: [(0, 1), (1, 0)], packedInputs: [2], packSize: 4, unpackSizes: [4, 4, 4]
        )
        let error = await Self.attempt(Self.archive(packed: [1, 2, 3, 4], header: loop), in: directory)
        #expect(error == .invalidHeader("folder's coder bindings (an unused coder)"))
        // Two coders feeding each other beside the main one: unreachable.
        let side = Self.header(
            coders: [([0x00], 1), ([0x00], 1), ([0x00], 1)], bindings: [(1, 2), (2, 1)], packedInputs: [0], packSize: 4, unpackSizes: [4, 4, 4]
        )
        #expect(await Self.attempt(Self.archive(packed: [1, 2, 3, 4], header: side), in: directory, name: "side.7z") != nil)
        // A binding to an input that doesn't exist, and to a coder that doesn't.
        for binding: (UInt64, UInt64) in [(5, 1), (1, 7)] {
            let bad = Self.header(
                coders: [([0x00], 1), ([0x00], 1)], bindings: [binding], packedInputs: [0], packSize: 4, unpackSizes: [4, 4]
            )
            #expect(await Self.attempt(Self.archive(packed: [1, 2, 3, 4], header: bad), in: directory, name: "bad\(binding.0).7z") != nil)
        }
    }

    @Test
    func hugeCountsAndSizesAreRefused() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let payload: [UInt8] = [1, 2, 3, 4]
        let cases: [(String, [UInt8])] = [
            ("folders", Self.header(coders: [([0x00], 1)], bindings: [], packedInputs: [0], packSize: 4, unpackSizes: [4], folders: 1 << 30)),
            ("files", Self.header(coders: [([0x00], 1)], bindings: [], packedInputs: [0], packSize: 4, unpackSizes: [4], files: 1 << 30)),
            ("pack size", Self.header(coders: [([0x00], 1)], bindings: [], packedInputs: [0], packSize: 1 << 40, unpackSizes: [4])),
            ("unpack size", Self.header(coders: [([0x00], 1)], bindings: [], packedInputs: [0], packSize: 4, unpackSizes: [1 << 62])),
            ("LZMA size", Self.header(coders: [([0x03, 0x01, 0x01], 1)], bindings: [], packedInputs: [0], packSize: 4, unpackSizes: [1 << 50])),
            ("coders", Self.header(coders: Array(repeating: ([0x00], 1), count: 65), bindings: [], packedInputs: [0], packSize: 4, unpackSizes: [4])),
            ("inputs", Self.header(coders: [([0x00], 1_000_000)], bindings: [], packedInputs: [0], packSize: 4, unpackSizes: [4])),
            ("method", Self.header(coders: [([0x7F, 0x7F, 0x7F], 1)], bindings: [], packedInputs: [0], packSize: 4, unpackSizes: [4])),
        ]
        for (name, header) in cases {
            let error = await Self.attempt(Self.archive(packed: payload, header: header), in: directory, name: "\(name).7z")
            #expect(error != nil, "\(name)")
        }
    }

    @Test
    func unsupportedMethodsAreNamed() async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        // Zstandard (7-Zip's forks' 04F71101).
        let header = Self.header(coders: [([0x04, 0xF7, 0x11, 0x01], 1)], bindings: [], packedInputs: [0], packSize: 4, unpackSizes: [4])
        let error = await Self.attempt(Self.archive(packed: [1, 2, 3, 4], header: header), in: directory)
        #expect(error == .unsupportedMethod(0x04F7_1101, "f0"))
        #expect(error?.description.contains("ZSTD") == true)
    }

    /// A decoder's limit isn't damage: its message says so (LZMA's dictionary past the decoder's limit).
    @Test
    func aLimitIsNotCorruption() {
        #expect(SevenZipError.decoding(.limitExceeded, "a").description == "'a' needs more memory to decompress than allowed.")
        #expect(SevenZipError.decoding(.invalidValue, "a").description.contains("corrupt"))
    }

    /// The builder's numbers (`append(_:as: .sevenZip)`) at every width's edges: the bytes the hand-written writer made
    /// (`Old7z.numberBytes`), read back whole by the parser.
    @Test
    func numbersAtEveryWidth() {
        var values: [UInt64] = [0, UInt64.max]
        for bits in stride(from: 7, through: 63, by: 7) {
            values += [(1 << UInt64(bits)) - 1, 1 << UInt64(bits)]
        }
        values += [1 << 63, (1 << 63) - 1]
        for value in values {
            let bytes = Self.number(value)
            #expect(bytes == Old7z.numberBytes(value), "\(value)")
            #expect(bytes.count == SevenZipNumber().byteCount(of: value), "\(value)")
            #expect(HeaderParserDifferentialTests.newNumber(bytes) == "\(value) \(bytes.count)", "\(value)")
        }
    }
}

/// Damage to real archives: every cut and every flipped byte of small ones.
@Suite(.diskLifetimes, .fixtures)
struct DamageTests {
    static let small = ["small", "small-ppmd", "small-bcj2", "small-copy", "small-aes-header"]

    @Test(arguments: small)
    func everyCutFails(name: String) throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let bytes = try [UInt8](Data(contentsOf: Fixtures.url("\(name).7z")))
        for cut in stride(from: 0, to: bytes.count, by: max(1, bytes.count / 300)) {
            let url = directory.path("cut.7z")
            try Data(bytes[0..<cut]).write(to: url)
            #expect(throws: SevenZipError.self, "cut at \(cut)") {
                _ = try SevenZipArchive(path: FilePath(url.path(percentEncoded: false)), password: Fixtures.password)
            }
        }
    }

    @Test(arguments: small)
    func everyFlippedByteFailsOrMatches(name: String) async throws {
        let directory = try TemporaryDirectory(prefix: "Native7zTests")
        defer { directory.remove() }
        let bytes = try [UInt8](Data(contentsOf: Fixtures.url("\(name).7z")))
        let reference = try Fixtures.archive(name, password: Fixtures.password)
        // An encrypted header derives its key (2^19 SHA-256 rounds) at every open: about a second in a debug build, so
        // there every 37th byte (every byte in an optimized one, and in the bulk set's cuts).
        let step = !isOptimizedBuild && name.contains("aes") ? 37 : 1
        for position in stride(from: 0, to: bytes.count, by: step) {
            var damaged = bytes
            damaged[position] ^= 0x55
            let url = directory.path("flipped.7z")
            try Data(damaged).write(to: url)
            // Opening fails, or verifying finds the damage, or the damage is in bytes nothing reads (padding).
            guard let archive = try? SevenZipArchive(path: FilePath(url.path(percentEncoded: false)), password: Fixtures.password) else {
                continue
            }
            let failures = try await archive.verify()
            if failures.isEmpty {
                // Nothing read differs: every entry's data is the same as the original's.
                for (entry, original) in zip(archive.entries, reference.entries) where entry.kind != .directory {
                    #expect(try archive.contents(of: entry) == reference.contents(of: original), "\(name): flipped byte \(position)")
                }
            }
        }
    }
}
