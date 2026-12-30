import Bytes
import BytesAsync
import BytesCompression
import BytesReferenceCodecs
import BytesTestSupport
import CabinetTestArchives
import Darwin
import Disk
import Dispatch
import FuzzCore
import NativeArchives
import StuffItTestArchives
import Synchronization
import System

/// Archives, through `Archive` as the tools and the app use it: listed, read, checked, and extracted, on one core or several, into a folder of its own that's
/// removed again. (The worker is in a sandbox that lets it write nowhere else.)
enum ArchiveTargets {
    static let targets: [FuzzTarget] = [
        archive("zip", ["nativezip-formats", "zip-legacy", "nativezip-split"], [".zip"], dictionary: [[0x50, 0x4B, 1, 2], [0x50, 0x4B, 3, 4], [0x50, 0x4B, 5, 6], [0x50, 0x4B, 6, 6], [0x50, 0x4B, 7, 8]]),
        archive("7z", ["native7z-formats", "native7z-zstd"], [".7z"], dictionary: [[0x21, 0x21, 1, 0], [3, 1, 1, 5], [3, 4, 1, 5], [3, 3, 1, 0x1B], [4, 1, 8], [6, 0xF1, 7, 1]]),
        archive("rar", ["rar-samples"], [".rar", ".cbr", ".exp", ".r00"], dictionary: [Array("Rar!\u{1A}\u{7}".utf8)]),
        archive("stuffit-archive", ["stuffit-samples"], [".sit", ".sitx", ".sea"], dictionary: ["SIT!", "rLau", "StuffIt!", "SITD"].map { Array($0.utf8) }),
        archive("compact-pro", ["compactpro-archives", "compactpro-samples"], [".cpt", ".sea"]) {
            let text = Codecs.samples[0], file = CompactProTestArchive.File("b", resourceFork: text, dataFork: Codecs.samples[1], lzh: true)
            return [CompactProTestArchive([.file(file), .file(.init("a", dataFork: text, lzh: false))]).encoded()]
        },
        archive("lha-archive", ["lha-samples"], [".lzh", ".lzs", ".lha"], dictionary: ["-lh0-", "-lh5-", "-lhd-", "-lh1-", "-lz5-", "-lh7-"].map { Array($0.utf8) }),
        archive("cab", ["cabinet-samples"], [".cab"], dictionary: [Array("MSCF".utf8), [0xFD, 0xFF], [0xFE, 0xFF], [0xFF, 0xFF]]) { cabinets() },
        archive("tnef", ["tnef-samples", "tnef-poi"], [".tnef", ".dat"], dictionary: [[0x78, 0x9F, 0x3E, 0x22], [2, 0x10, 0x90, 6, 0], [5, 0x90, 6, 0]]),
        archive("mac-encodings", ["mac-encodings", "stuffit-samples"], [".bin", ".hqx", ".uu", ".as"]),
        archive("aar", ["archive-coverage"], [".aar"], most: 64 << 10, dictionary: ["AA01", "TYP1", "PATP", "DATA", "DATB", "XATA", "SIZB", "LNKP", "YOP1", "YAFB"].map { Array($0.utf8) }) { appleArchives() },
        // (Behind its first segments' MACs nothing changed gets through: this is its headers. Its contents are `aar`'s.)
        archive("aea", [], []) { Codecs.files(["archive-coverage"], [".aea"], most: 32 << 20).map { Array($0.bytes.prefix(20000)) } },
        archive("tar", ["tar-sparse"], [".tar"], most: 24 << 10, dictionary: ["GNU.sparse.map=", "GNU.sparse.size=", "path=", "linkpath=", "SCHILY.xattr."].map { Array($0.utf8) }) { tars() },
        archive("cpio", [], []) { cpios() },
        archive("ar-deb", ["linux-packages"], [".deb", ".a"], dictionary: [Array("!<arch>\n".utf8), Array("!<thin>\n".utf8), Array("debian-binary".utf8)]),
        archive("rpm", ["linux-packages"], [".rpm"], dictionary: [[0xED, 0xAB, 0xEE, 0xDB], [0x8E, 0xAD, 0xE8, 1]]),
        archive("pkg", ["installer-packages"], [".pkg"], dictionary: [Array("xar!".utf8)]),
        archive("compressed-file", ["nativezip-lzma"], [".lzma"]) { compressedFiles() },
    ]

    /// What an archive may expand to before it's left alone.
    private static let most = 24 << 20

    private static func archive(
        _ name: String, _ folders: [String], _ suffixes: [String], most: Int = 48 << 10, dictionary: [[UInt8]] = [], made: @escaping @Sendable () -> [[UInt8]] = { [] }
    ) -> FuzzTarget {
        var target = FuzzTarget(name, seeds: { made() + Codecs.files(folders, suffixes, most: most, count: 80).map(\.bytes) }, repair: Repairs.archive) { folder in
            // `box` holds the archive's folder and the one it's extracted into, and nothing else, whatever names say.
            let box = folder + "/box"
            return { input in
                removeTree(box)
                guard mkdir(box, 0o755) == 0, mkdir(box + "/in", 0o755) == 0 else { return .wrong("can't make the target's folder: \(String(cString: strerror(errno)))") }
                let path = box + "/in/archive"
                guard write(input, path) else { return .wrong("can't write the archive") }
                let done = DispatchSemaphore(value: 0), answer = Mutex(FuzzOutcome.fine(outputByteCount: 0))
                let count = input.byteCount
                Task {
                    let outcome = await check(path, box: box, cores: count % 2 == 0 ? 1 : 4)
                    answer.withLock { $0 = outcome }
                    done.signal()
                }
                done.wait()
                removeTree(box)
                return answer.withLock { $0 }
            }
        }
        target.isParallel = true
        target.dictionary = dictionary
        target.maximumInputByteCount = max(64 << 10, most + (16 << 10))
        target.baseSeconds = 6
        target.baseMemory = 512 << 20
        return target
    }

    private static func write(_ input: RawSpan, _ path: String) -> Bool {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return input.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) } == input.byteCount
    }

    /// What reading gives: each entry's size and a hash of its bytes.
    private struct Sink: ContentSink {
        struct Content: Hashable { var byteCount = 0, hash: UInt64 = 0xCBF2_9CE4_8422_2325 }

        var contents: [Int: Content] = [:]
        var current = Content()
        var total = 0
        var failures: [String] = []
        var wrong: String?
        var isTooLong = false
        /// The entry that has begun and not ended.
        var open: Int?
        /// Whether an entry that was checked has as many bytes as it says.
        var statesSizes: Bool

        mutating func begin(_ item: ArchiveItem) -> ContentFlow {
            if open != nil { wrong = "an entry began in another" }
            open = item.index
            current = Content()
            return .continue
        }

        mutating func piece(_ bytes: RawSpan) -> ContentFlow {
            total += bytes.byteCount
            guard total <= ArchiveTargets.most else {
                isTooLong = true
                return .stop
            }
            current.byteCount += bytes.byteCount
            current.hash = ArchiveTargets.hash(bytes, from: current.hash)
            return .continue
        }

        mutating func end(_ item: ArchiveItem, verification: Verification) -> ContentFlow {
            if open != item.index { wrong = "another entry ended than began" }
            open = nil
            if case let .failed(error) = verification { failures.append("\(item.path): \(error)") }
            if case .checked = verification, statesSizes, let size = item.size, size != current.byteCount { wrong = "an entry that was checked has other bytes than the list says\n\(item.path) (\(item.index)): \(current.byteCount), not \(size)" }
            contents[item.index] = current
            return .continue
        }
    }

    /// Eight bytes at a time: megabytes go through it.
    fileprivate static func hash(_ bytes: RawSpan, from start: UInt64) -> UInt64 {
        // (By position in the entry, not in the piece: pieces differ. So a byte at a time where they'd fall apart is all it can be.)
        bytes.withUnsafeBytes { $0.reduce(start) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 } }
    }

    private static func check(_ path: String, box: String, cores: Int) async -> FuzzOutcome {
        let resources = SystemResources(coreLevels: [.init(.performance, count: cores)], memory: 1 << 30)
        let archive: Archive
        do { archive = try await Archive.open(at: FilePath(path)) } catch { return .fine(outputByteCount: 0) }
        defer { archive.close() }
        var options = ContentOptions(resources: resources)
        options.decoders = cores
        let list = await Result { try await archive.catalog(options: options) }
        var items: [ArchiveItem] = []
        switch list {
        case let .success(catalog):
            items = Array(catalog)
            // The app's tree over it.
            let tree = ArchiveTree(catalog)
            if tree.entryCount + tree.duplicateCount + tree.shadowedCount + tree.attachmentCount < 0 { return .wrong("negative counts") }
        case .failure: break
        }
        // (A RAR file's checksum decides, as in unrar: one that ends before its stated size is whole if that's right.)
        var sink = Sink(statesSizes: archive.format != .rar), readError: any Error?
        do { try await archive.read(ContentRequest(.selection(.all), occurrence: .all, followsLinks: false), options: options, into: &sink) } catch { readError = error }
        if let wrong = sink.wrong { return .wrong(wrong) }
        // What's longer than it's worth is only listed and read.
        guard !sink.isTooLong, items.reduce(0, { $0 &+ ($1.size ?? 0) }) <= most else { return .fine(outputByteCount: most) }

        var extraction = ArchiveOptions(resources: resources)
        extraction.decoders = cores
        extraction.disk.stopsOnFirstFailure = false
        var failures: [ArchiveFailure] = [], verifyError: any Error?
        do { failures = try await archive.verify(options: extraction) } catch { verifyError = error }
        let isRead = readError == nil && sink.failures.isEmpty, isVerified = verifyError == nil && failures.isEmpty
        // (A RAR copy of a file that isn't there: `unrar t` passes over it too.)
        if isVerified, !isRead {
            let reason = readError.map { "\($0)" } ?? sink.failures[0]
            if !reason.contains("refers to") { return .wrong("verified, and not read\n\(reason)") }
        }

        // Extracted, with someone who stops it if it goes on and on.
        let progress = ExtractionProgress()
        extraction.disk.progress = progress
        let final = extraction
        let task = Task { try await archive.extract(to: FilePath(box + "/out"), options: final) }
        let watch = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                if progress.bytes > most * 2 { task.cancel() }
            }
        }
        let result = await task.result
        watch.cancel()
        if let wrong = contained(box) { return .wrong(wrong) }
        switch result {
        case let .failure(error):
            if isDenied("\(error)") { return .wrong("wrote where it mustn't\n\(error)") }
        case let .success(summary):
            if let denied = summary.failures.first(where: { isDenied("\($0)") }) { return .wrong("wrote where it mustn't\n\(denied)") }
            guard summary.failures.isEmpty, summary.problems.isEmpty else { break }
            // Every byte of an extraction without failures was read before.
            if isRead, let wrong = compare(box + "/out", Set(sink.contents.values)) { return .wrong(wrong) }
            // (Only verifying looks at an RPM package's digests, as `rpm -K` does, and at a RAR 4 link's checksum, as `unrar t` does.)
            if !isVerified, !items.contains(where: { isNameless("\($0.path)") }) {
                let reason = verifyError.map { "\($0)" } ?? "\(failures[0])"
                let isRARLink = archive.format == .rar && items.contains { $0.kind == .symbolicLink && reason.contains("\($0.path): CRC") }
                if !reason.contains("the RPM"), !isRARLink { return .wrong("extracted without a failure, and not verified\n\(reason)") }
            }
        }
        return .fine(outputByteCount: sink.total * 3)
    }

    /// Whether nothing of a name is left once it's made safe: ZIP's extraction passes over such an entry (and says so only in an event), whatever is in it.
    private static func isNameless(_ path: String) -> Bool {
        path.prefix { $0 != "\0" }.split(whereSeparator: { $0 == "/" || $0 == "\\" }).allSatisfy { $0 == "." || $0 == ".." }
    }

    /// The sandbox's answer. (An archive's own device nodes and owners get it without one, and aren't asked for.)
    private static func isDenied(_ text: String) -> Bool { text.contains("not permitted") }

    private static func contained(_ box: String) -> String? {
        for (folder, allowed) in [(box, ["in", "out"]), (box + "/in", ["archive"])] {
            if let name = folderNames(folder).first(where: { !allowed.contains($0) }) { return "“\(name)” was written beside the destination" }
            if folder.hasSuffix("in"), folderNames(folder).isEmpty { return "the archive is gone" }
        }
        return nil
    }

    /// The files under `root` whose bytes aren't among those read.
    private static func compare(_ root: String, _ read: Set<Sink.Content>) -> String? {
        let paths = [strdup(root), nil]
        defer { free(paths[0]) }
        guard let walk = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return nil }
        defer { fts_close(walk) }
        while let entry = fts_read(walk) {
            guard Int32(entry.pointee.fts_info) == FTS_F, let path = entry.pointee.fts_accpath else { continue }
            let descriptor = open(path, O_RDONLY)
            // (Modes that don't let it be read.)
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            var content = Sink.Content()
            var buffer = [UInt8](repeating: 0, count: 64 << 10)
            while true {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                guard count > 0 else { break }
                content.byteCount += count
                content.hash = hash(buffer.span.bytes.extracting(first: count), from: content.hash)
            }
            // (An empty one may be what a resource fork or a link is on.)
            if content.byteCount > 0, !read.contains(content) { return "a file was extracted with \(content.byteCount) bytes that no entry was read with" }
        }
        return nil
    }

    // MARK: Seeds that TestData hasn't in small

    private static func cabinets() -> [[UInt8]] {
        let text = Codecs.samples[0], mixed = Codecs.samples[1]
        return [TestCabinet.Folder.stored(text), .msZip(mixed), .lzx(mixed, windowBits: 15), .quantum(text, windowBits: 12)].map { folder in
            TestCabinet(folders: [folder, .stored(text)], files: [
                .init("a.txt", folder: 0, offset: 0, size: 700), .init("dir\\b.txt", folder: 0, offset: 700, size: 900), .init("c", folder: 1, offset: 0, size: text.count),
            ]).bytes()
        }
    }

    private static func field(_ value: Int, _ digits: Int, radix: Int) -> [UInt8] {
        let text = Array(String(value, radix: radix).utf8)
        return [UInt8](repeating: 0x30, count: max(0, digits - text.count)) + text
    }

    private static let entries: [(name: String, mode: Int, data: [UInt8])] = [
        ("dir", 0o40755, []), ("dir/file.txt", 0o100644, Codecs.samples[0]), ("dir/link", 0o120777, Array("file.txt".utf8)), ("run", 0o100755, Array("#!/bin/sh\n".utf8)),
    ]

    private static func cpios() -> [[UInt8]] {
        func new(_ magic: String) -> [UInt8] {
            var bytes: [UInt8] = []
            for (index, entry) in (entries + [("TRAILER!!!", 0, [])]).enumerated() {
                let sum = magic == "070702" ? entry.data.reduce(0) { $0 + Int($1) } : 0
                let fields = [index + 1, entry.mode, 501, 20, 1, 1_700_000_000, entry.data.count, 1, 2, 0, 0, entry.name.utf8.count + 1, sum]
                bytes += Array(magic.utf8) + fields.flatMap { field($0, 8, radix: 16) } + Array(entry.name.utf8) + [0]
                bytes += [UInt8](repeating: 0, count: (4 - bytes.count % 4) % 4) + entry.data
                bytes += [UInt8](repeating: 0, count: (4 - bytes.count % 4) % 4)
            }
            return bytes
        }
        var old: [UInt8] = []
        for (index, entry) in (entries + [("TRAILER!!!", 0, [])]).enumerated() {
            old += Array("070707".utf8) + [1, index + 1, entry.mode, 501, 20, 1, 0].flatMap { field($0, 6, radix: 8) } + field(1_700_000_000, 11, radix: 8)
            old += field(entry.name.utf8.count + 1, 6, radix: 8) + field(entry.data.count, 11, radix: 8) + Array(entry.name.utf8) + [0] + entry.data
        }
        let all = [new("070701"), new("070702"), old]
        return all + all.map { Zlib.compress($0, windowBits: 31) }
    }

    private static func tar() -> [UInt8] {
        var bytes: [UInt8] = []
        for entry in entries {
            let isLink = entry.mode & 0o170000 == 0o120000
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ field: [UInt8], _ at: Int) { header.replaceSubrange(at..<(at + field.count), with: field) }
            put(Array(entry.name.utf8), 0)
            put(field(entry.mode & 0o7777, 7, radix: 8), 100)
            put(field(501, 7, radix: 8), 108)
            put(field(20, 7, radix: 8), 116)
            put(field(isLink ? 0 : entry.data.count, 11, radix: 8), 124)
            put(field(1_700_000_000, 11, radix: 8), 136)
            put([isLink ? 0x32 : entry.mode & 0o170000 == 0o40000 ? 0x35 : 0x30], 156)
            if isLink { put(entry.data, 157) }
            put(Array("ustar\u{0}00".utf8), 257)
            bytes += header + (isLink ? [] : entry.data)
            bytes += [UInt8](repeating: 0, count: (512 - bytes.count % 512) % 512)
        }
        bytes += [UInt8](repeating: 0, count: 1024)
        Repairs.archive(&bytes)
        return bytes
    }

    private static func tars() -> [[UInt8]] {
        let tar = tar()
        return [tar, Zlib.compress(tar, windowBits: 31), References.bzip2Encoded(tar), References.xzEncoded(tar), Codecs.encoded(tar, .zstd(level: 1))]
    }

    /// `AA01`, the header's size, and its fields: a type, a path, a mode, and data.
    private static func appleArchives() -> [[UInt8]] {
        var bytes: [UInt8] = []
        func little(_ value: Int, _ width: Int) -> [UInt8] { (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        for entry in entries {
            let kind = entry.mode & 0o170000
            var fields = Array("TYP1".utf8) + [kind == 0o40000 ? 0x44 : kind == 0o120000 ? 0x4C : 0x46]
            fields += Array("PATP".utf8) + little(entry.name.utf8.count, 2) + Array(entry.name.utf8) + Array("MOD2".utf8) + little(entry.mode & 0o7777, 2) + Array("UID2".utf8) + little(501, 2)
            if kind == 0o120000 { fields += Array("LNKP".utf8) + little(entry.data.count, 2) + entry.data }
            if kind == 0o100000 { fields += Array("DATA".utf8) + little(entry.data.count, 2) }
            bytes += Array("AA01".utf8) + little(fields.count + 6, 2) + fields + (kind == 0o100000 ? entry.data : [])
        }
        // And in the framing that its compressions share: a letter for each, the block size, and each block with its sizes.
        func big(_ value: Int) -> [UInt8] { little(value, 8).reversed() }
        func framed(_ letter: Character, _ encode: ([UInt8]) -> [UInt8]) -> [UInt8] {
            stride(from: 0, to: bytes.count, by: 1500).reduce(into: Array("pbz\(letter)".utf8) + big(1500)) { framed, at in
                let block = Array(bytes[at..<min(bytes.count, at + 1500)]), packed = encode(block)
                framed += big(block.count) + big(packed.count) + packed
            }
        }
        return [
            bytes, framed("e") { AppleCompression.encode($0, .lzfse) }, framed("4") { AppleCompression.encode($0, .lz4) }, framed("z") { Zlib.compress($0) }, framed("x") { References.xzEncoded($0) },
            framed("b") { AppleCompression.encode($0, .lzbitmap) }, framed("-") { $0 },
        ]
    }

    private static func compressedFiles() -> [[UInt8]] {
        let samples = Codecs.samples.prefix(3)
        return samples.flatMap { sample -> [[UInt8]] in
            [
                Zlib.compress(sample, windowBits: 31), References.bzip2Encoded(sample), References.xzEncoded(sample), Codecs.encoded(sample, .zstd(level: 3)), AppleCompression.encode(sample, .lzfse),
                Repairs.lzipMember(References.lzmaEncoded(sample, isLZMA2: false, isMarked: true), of: sample),
            ] + Repairs.lz4Frames(of: AppleCompression.encode(sample, .lz4Raw), size: sample.count)
        }
    }
}

/// `Result(catching:)` for what's asynchronous.
private extension Result where Failure == any Error {
    init(_ body: () async throws -> Success) async {
        do { self = try await .success(body()) } catch { self = .failure(error) }
    }
}
