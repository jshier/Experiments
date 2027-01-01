import Bytes
import BytesAsync
import BytesTestSupport
import Disk
import DiskTestSupport
import Foundation
import Testing

/// The ways a client hands a file's bytes to Disk, and who does: one test over all of them (``EveryWayTests``) says what a
/// user of the library relies on, whatever Disk does inside.
enum Handing: CaseIterable, Sendable, CustomTestStringConvertible {
    /// One write of the whole file: bytes in memory already (NativeAEA's small files, a ZIP's stored ones).
    case whole
    /// Several writes: a decoder's output (every format).
    case parts
    /// Several writes of a file whose size nobody knows (a `.gz`'s, a StuffIt X stream's).
    case unsized
    /// Parts at their offsets, the last first, where Disk takes them so (Native7z's blocks).
    case anyOrder
    /// Pieces the planner hands out as they're decoded (NativeAEA's and NativeMacEncodings' large files).
    case pieces
    /// The same, the size known with the last one only.
    case unsizedPieces
    /// Chunks of a solid stream that holds every file, decoded beside the plan (NativeCab, NativeStuffIt).
    case solid

    var testDescription: String { "\(self)" }
    /// Whether files come from the planner in pieces (empty ones and those with resource forks don't: no client's do).
    var isInPieces: Bool { self == .pieces || self == .unsizedPieces }
}

/// The machines an extraction is described for (`ExtractionSettings(resources:)`), whatever this one is.
enum Machine: CaseIterable, Sendable, CustomTestStringConvertible {
    /// Everything one at a time, as `unwrap -j 1` asks.
    case oneAtATime
    case twoCores, tenCores, thirtyTwoCores

    var testDescription: String { "\(self)" }

    var resources: SystemResources {
        switch self {
        case .oneAtATime, .tenCores:
            SystemResources(coreLevels: [.init(.performance, count: 8, clusterCores: 4), .init(.efficiency, count: 2, clusterCores: 2)], memory: 64 << 30)
        case .twoCores:
            SystemResources(coreLevels: [.init(.performance, count: 2, clusterCores: 2)], memory: 4 << 30)
        case .thirtyTwoCores:
            SystemResources(coreLevels: [.init(.performance, count: 24, clusterCores: 6), .init(.efficiency, count: 8, clusterCores: 4)], memory: 256 << 30)
        }
    }

    /// The settings for it; with `isTight`, little memory for what waits, a queue of two entries, and no more than 64 KiB of a file gathered.
    func settings(isTight: Bool = false) -> ExtractionSettings {
        var settings = ExtractionSettings(resources: resources)
        if self == .oneAtATime {
            settings.writers = 1
            settings.fileSystemWidth = 1
            settings.passWidth = 1
        }
        if isTight {
            settings.waitingBytes = 0
            settings.queueCapacity = 2
            settings.stagingCapacity = 64 << 10
        }
        return settings
    }
}

/// A file to extract, and what's expected of it.
struct SampleFile: Sendable {
    /// When its extended attributes are given to Disk: with it, or once it's planned (an archive's that follow the file).
    enum Attributes: Sendable { case none, withFile, afterwards }

    var path: String
    var bytes: [UInt8]
    var mode: UInt16 = 0o644
    var attributes = Attributes.none
    var resourceFork: [UInt8] = []
    /// Whether other names are linked to it.
    var isLinked = false
    var seconds: Int64 = 1_500_000_000

    var metadata: EntryMetadata { EntryMetadata(mode: mode, times: EntryTimes(modification: Timestamp(seconds: seconds))) }

    static let attribute: (name: String, value: [UInt8]) = ("com.example.sample", Array("sample".utf8))
}

/// A tree of every kind of item, and how it reads back.
enum SampleTree {
    /// Bytes that compress well and differ from one 4 KiB block to the next, so that a block in another's place shows.
    static func runs(_ count: Int, seed: UInt8 = 0) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count + 4_096)
        var block = 0
        while bytes.count < count {
            bytes.append(contentsOf: repeatElement(UInt8(truncatingIfNeeded: block &* 37 &+ block >> 8) ^ seed, count: 4_096))
            block += 1
        }
        bytes.removeSubrange(count...)
        return bytes
    }

    /// Files at every size something changes at (none, a byte, a block, a 64 KiB chunk, what's gathered, sixteen chunks), that compress and
    /// that don't, with every way their metadata comes, in folders listed before them, after them, and never; and small ones enough that
    /// they wait for one another.
    static let files: [SampleFile] = {
        var files = [
            SampleFile(path: "listed/empty", bytes: []),
            SampleFile(path: "listed/byte", bytes: [0x42], attributes: .afterwards),
            SampleFile(path: "listed/text", bytes: testBytes(5_000, seed: 1, compressible: true), attributes: .withFile),
            SampleFile(path: "listed/noise", bytes: testBytes(4_097, seed: 2, compressible: false), mode: 0o600, attributes: .afterwards, isLinked: true),
            SampleFile(path: "listed/closed/chunk", bytes: runs(65_536, seed: 3), mode: 0o444, attributes: .withFile),
            SampleFile(path: "un/listed/over", bytes: testBytes(65_537, seed: 4, compressible: true), mode: 0o755),
            SampleFile(path: "late/noise", bytes: testBytes(150_001, seed: 5, compressible: false), isLinked: true),
            SampleFile(path: "late/runs", bytes: runs(200_003, seed: 6), mode: 0o640, attributes: .afterwards),
            SampleFile(path: "forked", bytes: testBytes(3_000, seed: 7, compressible: true), resourceFork: testBytes(700, seed: 8, compressible: true)),
            SampleFile(path: "late/forked", bytes: runs(90_000, seed: 9), attributes: .withFile, resourceFork: runs(80_000, seed: 10)),
            SampleFile(path: "batches", bytes: runs(1_100_003, seed: 11)),
        ]
        let text = testBytes(20_000, seed: 12, compressible: true)
        for index in 0..<40 {
            files.append(SampleFile(path: "many/\(index % 3)/f\(index)", bytes: Array(text[(index * 211)..<(index * 211 + index * 97)]), attributes: index % 10 == 9 ? .withFile : .none))
        }
        for index in files.indices {
            files[index].seconds += Int64(index)
        }
        return files
    }()

    /// The same without the largest: for what's tried many times.
    static let smallFiles = files.filter { $0.bytes.count < 100_000 }

    static let folderTime = EntryTimes(modification: Timestamp(seconds: 1_400_000_000))
    static let copyTime = EntryTimes(modification: Timestamp(seconds: 1_450_000_000))
    /// The folders listed: before what's in them, but for `late`.
    static let folders: [(path: String, mode: UInt16)] = [("listed", 0o755), ("listed/closed", 0o555), ("bare", 0o700), ("late", 0o750)]
    /// Entries other than files and folders: two links to files, one to a link, a copy, a symbolic link, a FIFO.
    static let otherEntries = 6

    /// Plans the tree: `source`'s files in order, the rest around them.
    static func plan(
        _ planner: inout Planner<SampleSource>, _ source: SampleSource, storage: Storage
    ) async throws(DiskError) {
        for (path, mode) in folders where path != "late" {
            try withPath(path) { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: mode, times: folderTime)) }
        }
        try withPath("symbolic") { path throws(DiskError) in
            try planner.symbolicLink(path, target: Array("late/runs".utf8).span.bytes, metadata: EntryMetadata(times: folderTime))
        }
        for index in source.files.indices {
            let token = try await source.plan(index, &planner, storage: storage, tag: index)
            if source.files[index].path == "listed/noise" {
                try withPath("links/first") { path throws(DiskError) in try planner.hardLink(path, to: token) }
            }
        }
        try withPath("listed/noise") { target throws(DiskError) in
            try withPath("links/by-path") { path throws(DiskError) in try planner.hardLink(path, toPath: target) }
            try withPath("links/copy") { path throws(DiskError) in
                try planner.fileCopy(path, ofPath: target, metadata: EntryMetadata(mode: 0o604, times: copyTime))
            }
        }
        try withPath("links/first") { target throws(DiskError) in
            try withPath("links/of-a-link") { path throws(DiskError) in try planner.hardLink(path, toPath: target) }
        }
        try withPath("pipe") { path throws(DiskError) in try planner.specialFile(path, .fifo, metadata: EntryMetadata(mode: 0o600, times: folderTime)) }
        try withPath("late") { path throws(DiskError) in _ = try planner.directory(path, metadata: EntryMetadata(mode: 0o750, times: folderTime)) }
    }

    /// How `file` reads back, alone.
    static func item(_ file: SampleFile, quarantine: [UInt8]?) -> TreeItem {
        let disk = TestDisk.current
        var attributes: [String: [UInt8]] = [:]
        if disk.has(.extendedAttributes) {
            if file.attributes != .none { attributes[SampleFile.attribute.name] = SampleFile.attribute.value }
            if !file.resourceFork.isEmpty { attributes["com.apple.ResourceFork"] = file.resourceFork }
            attributes["com.apple.quarantine"] = quarantine
        }
        return TreeItem(
            kind: .file, mode: file.mode, modification: TreeItem.Time(seconds: Int(file.seconds)), contents: file.bytes, attributes: attributes,
            hardLinks: [file.path]
        )
    }

    /// The whole tree as it reads back (``read(_:)``).
    static func expected(_ files: [SampleFile], quarantine: [UInt8]? = nil) -> [String: TreeItem] {
        let disk = TestDisk.current
        let inherited = disk.has(.extendedAttributes) && quarantine != nil ? ["com.apple.quarantine": quarantine!] : [:]
        var tree: [String: TreeItem] = [:]
        // The folders above each file: made on the way, as `mkdir` makes them.
        for file in files + [SampleFile(path: "links/first", bytes: [])] {
            var folder = Substring(file.path)
            while let slash = folder.lastIndex(of: "/") {
                folder = folder[..<slash]
                tree[String(folder)] = TreeItem(kind: .directory, mode: UInt16(0o755 & ~Umask.current), attributes: inherited, hardLinks: [])
            }
        }
        for (path, mode) in folders {
            tree[path] = TreeItem(kind: .directory, mode: mode, modification: TreeItem.Time(seconds: 1_400_000_000), attributes: inherited, hardLinks: [])
        }
        for file in files {
            tree[file.path] = item(file, quarantine: quarantine)
        }
        let names = ["links/by-path", "links/first", "links/of-a-link", "listed/noise"]
        var linked = tree["listed/noise"]!
        for name in names {
            linked.hardLinks = disk.has(.hardLinks) ? names : [name]
            tree[name] = linked
        }
        tree["links/copy"] = TreeItem(
            kind: .file, mode: 0o604, modification: TreeItem.Time(seconds: 1_450_000_000), contents: linked.contents, attributes: inherited, hardLinks: ["links/copy"]
        )
        // (A link's own mode is the platform's affair.)
        tree["symbolic"] = TreeItem(kind: .symbolicLink, mode: 0, modification: TreeItem.Time(seconds: 1_400_000_000), linkTarget: "late/runs", attributes: inherited, hardLinks: [])
        // (No quarantine: `aa extract` gives a FIFO none either.)
        tree["pipe"] = TreeItem(kind: .fifo, mode: 0o600, modification: TreeItem.Time(seconds: 1_400_000_000), attributes: [:], hardLinks: [])
        return tree
    }

    /// A tree as ``expected(_:quarantine:)`` describes one: without the time of a folder nobody set it for.
    static func read(_ directory: URL) throws -> [String: TreeItem] {
        var tree = try readTree(directory, including: [.contents, .modification, .attributes, .hardLinks])
        for (path, item) in tree {
            if item.kind == .directory, item.modification?.seconds != 1_400_000_000 { tree[path]!.modification = nil }
            if item.kind == .symbolicLink { tree[path]!.mode = 0 }
        }
        return tree
    }

    /// How `tree` differs from `expected`: a line for each item, none if they agree.
    static func differences(_ tree: [String: TreeItem], _ expected: [String: TreeItem]) -> [String] {
        var lines: [String] = []
        for path in Set(tree.keys).union(expected.keys).sorted() {
            let item = tree[path], wanted = expected[path]
            guard item != wanted else { continue }
            guard let item, let wanted else {
                lines.append("\(path): \(item.map { "\($0), not expected" } ?? "missing")")
                continue
            }
            lines.append("\(path): \(item), expected \(wanted)\(item.contents == wanted.contents ? "" : " (other contents)")")
        }
        return lines
    }
}

/// The tree's files, handed over one way.
final class SampleSource: ContentSource, PieceSource, Sendable {
    /// A piece's own memory, which Disk may write over, as long as someone holds it.
    final class Piece: @unchecked Sendable {
        // Unchecked: filled here, then only the writer's that has the piece.
        let memory: UnsafeMutableRawBufferPointer
        /// Whether reading it fails.
        let isBad: Bool

        init(_ bytes: ArraySlice<UInt8>, isBad: Bool) {
            let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: max(1, bytes.count), alignment: 16)
            bytes.withUnsafeBytes { memory.copyMemory(from: $0) }
            self.memory = memory
            self.isBad = isBad
        }

        deinit { memory.deallocate() }
    }

    enum Contents: Sendable {
        case file(Int)
        case piece(Piece)
    }

    let files: [SampleFile]
    let handing: Handing
    let pieceSize: Int
    /// The file whose source fails, after its last byte (a checksum that comes out wrong), or in a piece of it.
    let failing: Int?
    /// Contents given to Disk, once more for each time it holds one longer, and those it gave back.
    let given = Watched(0), released = Watched(0)
    /// Of a solid stream: every file's place in it, and the memory it's decoded into.
    let table: SolidStreamTable<DecodingFailure>?
    private let pool: AsyncSegmentBufferPool, budget = AsyncOrderedByteBudget(capacity: 1)

    init(_ files: [SampleFile], _ handing: Handing, pieceSize: Int = 20_011, failing: Int? = nil) {
        self.files = files
        self.handing = handing
        self.pieceSize = pieceSize
        self.failing = failing
        pool = AsyncSegmentBufferPool(segments: 1, bufferSize: 32 << 10, capacity: 4, maximumReservation: 4)
        var ranges: [Range<Int>] = [], end = 0
        for file in files {
            ranges.append(end..<(end + file.bytes.count))
            end += file.bytes.count
        }
        table = handing == .solid ? SolidStreamTable(segment: 0, files: ranges, pool: pool) : nil
    }

    /// Whether everything given came back, each once.
    var isEverythingReleased: Bool { given.value == released.value }

    /// Runs `plan`, a solid stream's decoding beside it as a format's is.
    func decoding(_ plan: () async throws(DiskError) -> Void) async throws(DiskError) {
        guard let table else { return try await plan() }
        let files = files, budget = budget, pool = pool
        try await withBackgroundWork {
            var file = 0, offset = 0
            await table.decode(within: budget, bytes: 1, stopped: DecodingFailure(file: -1)) { output throws(DecodingFailure) in
                while output.freeCapacity > 0 {
                    let bytes = files[file].bytes, count = min(output.freeCapacity, bytes.count - offset)
                    output.append(copying: bytes.span.bytes.extracting(offset..<(offset + count)))
                    offset += count
                    if offset == bytes.count { (file, offset) = (file + 1, 0) }
                }
            }
        } stoppingWith: {
            pool.close()
            budget.close()
        } _: { () async throws(DiskError) in
            try await plan()
        }
    }

    /// Plans file `index` at its path, its attributes as it says.
    func plan(_ index: Int, _ planner: inout Planner<SampleSource>, storage: Storage, tag: Int) async throws(DiskError) -> EntryToken {
        let file = files[index]
        let name = Array(file.path.utf8)
        let attributes = file.attributes == .none ? [] : WriterAttributeTests.blob([SampleFile.attribute])
        let token: EntryToken
        if handing.isInPieces, !file.bytes.isEmpty, file.resourceFork.isEmpty {
            let path = try EntryPath(validating: name.span.bytes)
            let isLate = file.attributes != .none
            let large = handing == .pieces
                ? try await planner.beginLargeFile(
                    path, size: file.bytes.count, metadata: file.metadata, storage: storage, first: file.bytes.span.bytes, minimumPieceSize: pieceSize,
                    attachments: isLate, hardLinked: file.isLinked, tag: tag
                )
                : try await planner.beginStreamedFile(path, metadata: file.metadata, attachments: isLate, hardLinked: file.isLinked, tag: tag)
            token = large.entry
            // (A file that failed has nothing to add to.)
            if isLate, token != .none { try planner.addExtendedAttributes(attributes.span.bytes, to: token) }
            var offset = 0
            while offset < file.bytes.count {
                let end = min(file.bytes.count, offset + pieceSize)
                given.update { $0 += 1 }
                let piece = Piece(file.bytes[offset..<end], isBad: index == failing && end == file.bytes.count)
                try await planner.piece(.piece(piece), of: large, at: offset, count: end - offset, isLast: end == file.bytes.count)
                offset = end
            }
            return token
        }
        given.update { $0 += 1 }
        token = try await planner.file(
            EntryPath(validating: name.span.bytes), size: handing == .unsized ? nil : file.bytes.count, contents: .file(index), metadata: file.metadata,
            storage: storage, attachments: file.attributes == .afterwards,
            extendedAttributes: file.attributes == .withFile ? attributes.span.bytes : RawSpan(), hardLinked: file.isLinked,
            resourceForkSize: file.resourceFork.count, tag: tag
        )
        if file.attributes == .afterwards, token != .none { try planner.addExtendedAttributes(attributes.span.bytes, to: token) }
        return token
    }

    func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<DecodingFailure>) {
        guard case let .file(index) = contents else { preconditionFailure("a piece isn't written by its source") }
        let file = files[index]
        // The fork before the data, or after it.
        if index % 2 == 0 { try await writeFork(of: file, to: &output) }
        if let table {
            try await output.write(index, of: table)
        } else {
            do throws(DiskError) {
                try await writeData(of: file, to: &output)
            } catch {
                throw .disk(error)
            }
        }
        if index % 2 == 1 { try await writeFork(of: file, to: &output) }
        if index == failing { throw .source(DecodingFailure(file: index)) }
    }

    private func writeData(of file: SampleFile, to output: inout FileOutput) async throws(DiskError) {
        let count = file.bytes.count
        if handing == .whole { return try await output.write(file.bytes.span.bytes) }
        // Three parts, none alike, and none even (one that's empty isn't written: no client's are).
        let cuts = [0, count / 5, count / 5 + count / 2, count]
        if handing == .anyOrder, output.takesAnyOrder() {
            for part in [2, 0, 1] {
                try await output.write(file.bytes.span.bytes.extracting(cuts[part]..<cuts[part + 1]), at: cuts[part])
            }
            return
        }
        for part in 0..<3 where cuts[part] < cuts[part + 1] {
            try await output.write(file.bytes.span.bytes.extracting(cuts[part]..<cuts[part + 1]))
        }
    }

    private func writeFork(of file: SampleFile, to output: inout FileOutput) async throws(EntryError<DecodingFailure>) {
        let count = file.resourceFork.count
        for part in [0..<(count / 3), (count / 3)..<count] where !part.isEmpty {
            do throws(DiskError) {
                try await output.writeResourceFork(file.resourceFork.span.bytes.extracting(part))
            } catch {
                throw .disk(error)
            }
        }
    }

    func release(_ contents: Contents) {
        if let table, case let .file(index) = contents { table.releaseAll(index) }
        released.update { $0 += 1 }
    }

    func retain(_ contents: Contents) { given.update { $0 += 1 } }

    func withPiece<R>(_ contents: Contents, _ body: (inout MutableRawSpan) throws(DiskError) -> R) throws(DiskError) -> R {
        guard case let .piece(piece) = contents else { preconditionFailure("a file isn't a piece") }
        if piece.isBad { throw .invalidMetadata("a bad piece") }
        var span = MutableRawSpan(_unsafeBytes: piece.memory)
        return try body(&span)
    }
}
