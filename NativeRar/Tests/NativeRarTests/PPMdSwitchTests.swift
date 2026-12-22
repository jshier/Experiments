import Bytes
import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import Foundation
import NativeRar
import Synchronization
import Testing

/// Streams that start with LZ and switch to PPMd past their first block, as WinRAR writes them (S3 has 34 files whose
/// first block is LZ and whose second resets a 25 MiB model). The model is never peeked, so never budgeted: the decoder
/// refuses it (`limitExceeded`), and extraction takes it from the budget and decodes the stream again, or, where the
/// budget hasn't it free, defers the rest of the stream to a second pass (Disk parks its files and queues them again);
/// verification verifies it again after the others. Built from a minimal RAR 2.9 LZ block (``RAR29LZBlock``) and a sample's PPMd
/// data (junrar's `legit-maxmb63`: a 64 MiB model), compared byte for byte with `unrar x`.
@Suite(.reference, .diskLifetimes)
struct PPMdSwitchTests {
    static let sample = "junrar/test/resources/com/github/junrar/ppm/legit-maxmb63.rar"

    /// The sample's one file: its packed data (a PPMd block resetting the model first) and contents.
    static func sampleFile() throws -> (packed: [UInt8], contents: [UInt8]) {
        let bytes = try Array(Data(contentsOf: URL(filePath: Samples.path(sample).string)))
        // The first file header after the signature (7 bytes) and the main header: its size at +5, packed size at +7.
        var offset = 7
        while offset + 7 <= bytes.count, bytes[offset + 2] != 0x74 {
            offset += Int(bytes[offset + 5]) | Int(bytes[offset + 6]) << 8
        }
        let headerSize = Int(bytes[offset + 5]) | Int(bytes[offset + 6]) << 8
        let packedSize = (0..<4).reduce(0) { $0 | Int(bytes[offset + 7 + $1]) << (8 * $1) }
        let packed = Array(bytes[(offset + headerSize)..<(offset + headerSize + packedSize)])
        let archive = try RarArchive(path: Samples.path(sample))
        defer { archive.close() }
        let entry = try #require(archive.entries.first { $0.kind == .file })
        return try (packed, archive.contents(of: entry))
    }

    enum Shape: CaseIterable, CustomStringConvertible {
        /// One file: LZ literals, then (new tables, in the file) the sample's PPMd block.
        case midFile
        /// A solid stream: an LZ file, then a solid file starting with the PPMd block, then another solid file.
        case midStream

        var description: String { self == .midFile ? "mid-file" : "mid-stream" }
    }

    /// The archive, and each file's name and contents.
    static func archive(_ shape: Shape, literals: Int) throws -> (bytes: [UInt8], files: [(String, [UInt8])]) {
        let (ppmd, contents) = try sampleFile()
        let lz = [UInt8](repeating: 0x41, count: literals)
        switch shape {
        case .midFile:
            let data = RAR29LZBlock.literals(0x41, count: literals, then: .newTables) + ppmd
            let all = lz + contents
            return (
                RAR4Builder.archive(
                    RAR4Builder.main(), RAR4Builder.file(Array("a".utf8), data: data, method: 0x33, crc: CRC32.checksum(all.span.bytes), unpackedSize: UInt32(all.count)),
                    RAR4Builder.end
                ),
                [("a", all)]
            )
        case .midStream:
            let first = RAR29LZBlock.literals(0x41, count: literals, then: .newFile)
            // The third: solid, continuing the second's PPMd model with its own block (the sample's again would reset it:
            // a new model of the same size, as good a test of continuing).
            return (
                RAR4Builder.archive(
                    RAR4Builder.main(flags: 0x08),
                    RAR4Builder.file(Array("a".utf8), data: first, method: 0x33, crc: CRC32.checksum(lz.span.bytes), unpackedSize: UInt32(lz.count)),
                    RAR4Builder.file(
                        Array("b".utf8), data: ppmd, flags: 0x10, method: 0x33, crc: CRC32.checksum(contents.span.bytes),
                        unpackedSize: UInt32(contents.count)
                    ),
                    RAR4Builder.end
                ),
                [("a", lz), ("b", contents)]
            )
        }
    }

    /// Extracted (through the writers and through the stream workers) and verified at budgets of 1 MiB and 1 GiB:
    /// unrar's bytes, no failures, exact progress (a deferred file counted once), at most the second pass's share (the
    /// largest model) beyond the budget.
    @Test(.ownThreads(timeLimit: .minutes(5)), arguments: Shape.allCases, [1 << 20, 1 << 30])
    func extractedAndVerified(_ shape: Shape, _ budget: Int) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarPPMdSwitch")
        defer { directory.remove() }
        // Past the writers' buffer (8 MiB), so a writer has written part of the file when the model is refused.
        let (bytes, files) = try Self.archive(shape, literals: 9 << 20)
        let path = try RobustnessTests.write(bytes, "switch.rar", in: directory)
        // The fixture itself against unrar, where it runs; what's extracted is checked against `files` everywhere.
        if OwnerRecordTests.unrarRuns {
            let reference = directory.path("unrar")
            try FileManager.default.createDirectory(at: reference, withIntermediateDirectories: true)
            _ = try ExternalTool.run(OwnerRecordTests.unrar, ["x", "-idq", path.string, reference.path(percentEncoded: false) + "/"])
            for (name, contents) in files {
                #expect(try Data(contentsOf: reference.appending(path: name)) == Data(contents), "unrar's \(name)")
            }
        }
        let archive = try RarArchive(path: path)
        defer { archive.close() }
        for byWriters in [true, false] {
            var options = RarExtractionOptions()
            options.decoderMemory = budget
            options.writerDecodedLimit = byWriters ? .max : 0
            options.disk.stopsOnFirstFailure = false
            options.probe = ExtractionProbe()
            let progress = ExtractionProgress()
            options.disk.progress = progress
            let out = RobustnessTests.output(directory, "out-\(byWriters)")
            let summary = try await archive.extract(to: out, options: options)
            let largest = options.probe!.largestDecoderMemory
            // Through the stream workers (every solid stream's), a model past a 1 MiB budget isn't free: those files are
            // deferred, and written in the second pass.
            let deferred = budget < 64 << 20 && (!byWriters || shape == .midStream)
            #expect(summary.failures.isEmpty, "\(shape) \(byWriters): \(summary.failures)")
            for (name, contents) in files {
                #expect(try Data(contentsOf: URL(filePath: out.string).appending(path: name)) == Data(contents), "\(shape) \(byWriters): \(name)")
            }
            let total = files.reduce(0) { $0 + $1.1.count }
            #expect(progress.entries == files.count && progress.bytes == total, "\(shape) \(byWriters): \(progress.entries) \(progress.bytes)")
            #expect(progress.finishedBytes == total, "\(shape) \(byWriters): \(progress.finishedBytes)")
            // The model (64 MiB) beside a window (at least 256 KiB) and the decoder (9 MiB); deferred, the second pass's
            // share: the largest model (257 MiB) beside them.
            #expect(largest <= max(budget, ((deferred ? 257 : 64) + 4 + 9) << 20), "\(shape) \(byWriters): \(largest)")
            #expect(largest >= 64 << 20, "\(shape) \(byWriters): \(largest)")
        }
        var options = RarExtractionOptions()
        options.decoderMemory = budget
        options.probe = ExtractionProbe()
        #expect(try await archive.verify(options: options).isEmpty)
        #expect(options.probe!.largestDecoderMemory <= max(budget, (257 + 4 + 9) << 20))
    }

    /// The mid-stream archive through the stream workers at 1 MiB (deferred, written in the second pass) with one
    /// writer, which writes the first pass's files and then the second's: no wait on itself. Small chunks (8 KiB, four
    /// in the pool) so the stream outgrows its reservation: the second pass's chunks cycle only if the file written in
    /// the first is released before its workers start, and its files are queued while they decode.
    @Test(.ownThreads(timeLimit: .minutes(1))) func deferredWithOneWriter() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarPPMdOneWriter")
        defer { directory.remove() }
        let (bytes, files) = try Self.archive(.midStream, literals: 1 << 16)
        let archive = try RarArchive(path: RobustnessTests.write(bytes, "switch.rar", in: directory))
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.decoderMemory = 1 << 20
        options.disk.writers = 1
        options.maxDecoders = 1
        options.chunkSize = 1 << 13
        options.decodingMemory = 1 << 15
        let out = RobustnessTests.output(directory)
        let summary = try await archive.extract(to: out, options: options)
        #expect(summary.failures.isEmpty, "\(summary.failures)")
        for (name, contents) in files {
            #expect(try Data(contentsOf: URL(filePath: out.string).appending(path: name)) == Data(contents), "\(name)")
        }
    }

    /// Cancelled while the second pass writes the deferred file: the extraction throws `cancelled`, and the file isn't
    /// left half-written.
    @Test(.ownThreads(timeLimit: .minutes(1))) func cancelledInTheSecondPass() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarPPMdCancel")
        defer { directory.remove() }
        let (bytes, _) = try Self.archive(.midStream, literals: 1 << 16)
        let archive = try RarArchive(path: RobustnessTests.write(bytes, "switch.rar", in: directory))
        defer { archive.close() }
        let extraction = Mutex<Task<RarSummary, any Error>?>(nil)
        let writes = Mutex(0)
        var options = RarExtractionOptions()
        options.decoderMemory = 1 << 20
        options.disk.stopsOnFirstFailure = false
        // The second write of entry 1 ("b") is the second pass's.
        options.beforeWrite = { entry in
            guard entry == 1, writes.withLock({ $0 += 1; return $0 }) == 2 else { return }
            extraction.withLock { $0 }?.cancel()
        }
        let out = RobustnessTests.output(directory)
        let task = Task(executorPreference: OwnThreads.executor) { [options] in try await archive.extract(to: out, options: options) }
        extraction.withLock { $0 = task }
        await #expect(throws: RarError.cancelled) { _ = try await task.value }
        #expect(writes.withLock { $0 } == 2)
        #expect(!FileManager.default.fileExists(atPath: out.appending("b").string))
    }

    /// The second pass fails where the stream is broken past the switch (PPMd bytes changed): that file's failure, the
    /// same as verification's, never a deferral or `limitExceeded`; the file before it is written.
    @Test(.ownThreads(timeLimit: .minutes(5))) func failureInTheSecondPass() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarPPMdBroken")
        defer { directory.remove() }
        var (bytes, files) = try Self.archive(.midStream, literals: 1 << 16)
        // Bytes near the end of the archive (the PPMd data, before the end header's 7) changed.
        for offset in (bytes.count - 64)..<(bytes.count - 32) {
            bytes[offset] ^= 0x5A
        }
        let archive = try RarArchive(path: RobustnessTests.write(bytes, "switch.rar", in: directory))
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.decoderMemory = 1 << 20
        options.disk.stopsOnFirstFailure = false
        let out = RobustnessTests.output(directory)
        let summary = try await archive.extract(to: out, options: options)
        #expect(summary.failures.map(\.entry.path) == ["b"], "\(summary.failures)")
        let error = try #require(summary.failures.first?.error)
        #expect(!error.isLimitExceeded && error != .disk(.deferred), "\(error)")
        #expect(try Data(contentsOf: URL(filePath: out.string).appending(path: "a")) == Data(files[0].1))
        #expect(!FileManager.default.fileExists(atPath: out.appending("b").string))
        let verified = try await archive.verify(options: options)
        #expect(verified.map(\.error) == [error], "\(verified)")
    }

    /// A solid stream whose files each reset the PPMd model a MiB larger than the last (the review's probe): each
    /// larger model is taken from the budget (the stream decoded again to where it was), doubled each time, so the
    /// stream is decoded again a few times, not once per file. (The files' checksums are left 0: only the work counts.)
    @Test(.ownThreads(timeLimit: .minutes(5))) func largerModelsAreTakenGeometrically() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeRarPPMdSteps")
        defer { directory.remove() }
        let (ppmd, contents) = try Self.sampleFile()
        let literals = 1 << 16, count = 16
        let lz = [UInt8](repeating: 0x41, count: literals)
        var entries = RAR4Builder.file(
            Array("a".utf8), data: RAR29LZBlock.literals(0x41, count: literals, then: .newFile), method: 0x33,
            crc: CRC32.checksum(lz.span.bytes), unpackedSize: UInt32(lz.count)
        )
        for index in 0..<count {
            var block = ppmd
            // MaxMB: models of 2, 3, 4, … MiB.
            block[1] = UInt8(index + 1)
            entries += RAR4Builder.file(Array("b\(index)".utf8), data: block, flags: 0x10, method: 0x33, crc: 0, unpackedSize: UInt32(contents.count))
        }
        let archive = try RarArchive(path: RobustnessTests.write(RAR4Builder.archive(RAR4Builder.main(flags: 0x08), entries, RAR4Builder.end), "steps.rar", in: directory))
        defer { archive.close() }
        var options = RarExtractionOptions()
        options.writerDecodedLimit = 0
        options.disk.stopsOnFirstFailure = false
        options.probe = ExtractionProbe()
        _ = try await archive.extract(to: RobustnessTests.output(directory), options: options)
        let total = literals + count * contents.count
        let decoded = options.probe!.decodedBytes, replayed = options.probe!.replayedBytes
        // Raised at files 0, 1, 2, 4, 8 and 15 (2, 4, 8, 16, 32 MiB): about twice the stream decoded again. Once per
        // file, it was 7.5 times.
        #expect(decoded <= total + total / 4, "\(decoded) of \(total)")
        #expect(replayed > 0 && replayed <= 5 * total / 2, "\(replayed) of \(total)")
    }
}

/// A minimal RAR 2.9 LZ block (unrar's `ReadTables30` and `Unpack29`): its tables code one literal and symbol 256
/// only, then the literal repeated, then 256 and what follows (unrar's `ReadEndOfBlock`).
enum RAR29LZBlock {
    enum End {
        /// The file ends; the next (solid) starts with tables.
        case newFile
        /// New tables in this file: the next block starts at the next byte (`ReadTables30` aligns), LZ or PPMd.
        case newTables
    }

    static func literals(_ literal: UInt8, count: Int, then end: End) -> [UInt8] {
        var bits = BitsOut()
        // An LZ block (bit 15 clear), the old table cleared (bit 14 clear).
        bits.put(0, 2)
        // The bit lengths' lengths (20, four bits each): 1 for symbols 0 and 1; 15 then 15 is 15 + 2 zeros; then 0.
        for nibble in [1, 1, 15, 15, 0] {
            bits.put(nibble, 4)
        }
        // The 404 lengths (main, distances, low distances, repeats), each coded by symbol 0 (code 0) or 1 (code 1): the
        // literal and 256 one bit long, everything else absent.
        for symbol in 0..<404 {
            bits.put(symbol == Int(literal) || symbol == 256 ? 1 : 0, 1)
        }
        // Canonical codes: the literal (the smaller symbol) is 0, 256 is 1.
        for _ in 0..<count {
            bits.put(0, 1)
        }
        bits.put(1, 1)
        switch end {
        case .newFile: bits.put(0b01, 2)
        case .newTables: bits.put(1, 1)
        }
        return bits.bytes
    }

    /// Bits written most significant first.
    struct BitsOut {
        var bytes: [UInt8] = []
        var count = 0

        mutating func put(_ value: Int, _ width: Int) {
            for bit in stride(from: width - 1, through: 0, by: -1) {
                if count & 7 == 0 { bytes.append(0) }
                if (value >> bit) & 1 == 1 { bytes[bytes.count - 1] |= 0x80 >> UInt8(count & 7) }
                count += 1
            }
        }
    }
}
