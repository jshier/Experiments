import BytesAsync
import BytesTesting
import Darwin
import Disk
import DiskTestSupport
import Foundation
import Synchronization
import System
import Testing

/// Files in memory whose writes can be held at a gate or made to yield, each start and release recorded: to force which of
/// two entries at one item is under way when the later is planned, and to watch a waiting writer.
final class GatedSource: ContentSource, PieceSource, @unchecked Sendable {
    // Unchecked: the arrays are set before the extraction and only read during it; the records are `Mutex`es.
    let files: [[UInt8]]
    /// Yields before each listed file's write (stress without real-time delays).
    let yields: [Int: Int]
    let gates: [Int: AsyncLatch]
    let failing: Set<Int>
    /// Called as each file's write starts (its writer is past any wait), before its gate.
    let onStart: (@Sendable (Int) -> Void)?
    /// Each file's start and release, in order: tests wait on them with `events.until`.
    let events = Watched(Events())
    let pieceStorage: [UnsafeMutableRawBufferPointer]

    init(
        _ files: [[UInt8]], yields: [Int: Int] = [:], gates: [Int: AsyncLatch] = [:], failing: Set<Int> = [], pieces: [[UInt8]] = [],
        onStart: (@Sendable (Int) -> Void)? = nil
    ) {
        self.files = files
        self.yields = yields
        self.gates = gates
        self.failing = failing
        self.onStart = onStart
        pieceStorage = pieces.map { piece in
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: max(1, piece.count), alignment: 16)
            piece.withUnsafeBytes { buffer.copyMemory(from: $0) }
            return buffer
        }
    }

    deinit {
        for buffer in pieceStorage {
            buffer.deallocate()
        }
    }

    /// A file (`index >= 0`) or a piece (`-1 - index`).
    typealias Contents = Int

    func write(_ contents: Int, to output: inout FileOutput) async throws(EntryError<DecodingFailure>) {
        events.update { $0.started.append(contents) }
        onStart?(contents)
        if let gate = gates[contents] { await gate.wait() }
        for _ in 0..<(yields[contents] ?? 0) {
            await Task.yield()
        }
        if failing.contains(contents) { throw .source(DecodingFailure(file: contents)) }
        let bytes = files[contents]
        do throws(DiskError) {
            try await output.write(bytes.span.bytes)
        } catch {
            throw .disk(error)
        }
    }

    func release(_ contents: Int) {
        events.update { $0.released.append(contents) }
    }

    func withPiece<R>(_ contents: Int, _ body: (inout MutableRawSpan) throws(DiskError) -> R) throws(DiskError) -> R {
        var span = MutableRawSpan(_unsafeBytes: pieceStorage[-1 - contents])
        return try body(&span)
    }

    func hasStarted(_ index: Int) -> Bool { events.value.started.contains(index) }
    func wasReleased(_ index: Int) -> Bool { events.value.released.contains(index) }

    /// What a ``GatedSource`` has seen.
    struct Events: Sendable {
        var started: [Int] = []
        var released: [Int] = []
    }
}

/// A value tests wait on without polling: ``until(_:)`` returns once the value satisfies a condition, woken by the
/// ``update(_:)`` that made it so, or once the waiting task is cancelled (a time limit's cancellation ends the wait, and
/// the test's expectations then fail).
final class Watched<Value: Sendable>: Sendable {
    private struct Waiter {
        let condition: @Sendable (Value) -> Bool
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct State {
        var value: Value
        var waiters: [Int: Waiter] = [:]
        var next = 0
    }

    private let state: Mutex<State>

    init(_ value: Value) { state = Mutex(State(value: value)) }

    var value: Value { state.withLock { $0.value } }

    /// Changes the value and resumes every waiter whose condition now holds.
    func update(_ body: (inout Value) -> Void) {
        let ready = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            body(&state.value)
            var ready: [CheckedContinuation<Void, Never>] = []
            for (id, waiter) in state.waiters where waiter.condition(state.value) {
                ready.append(waiter.continuation)
                state.waiters[id] = nil
            }
            return ready
        }
        for continuation in ready {
            continuation.resume()
        }
    }

    /// Suspends until `condition` holds for the value (at once if it does), or the task is cancelled.
    func until(_ condition: @escaping @Sendable (Value) -> Bool) async {
        let id = state.withLock { state in
            defer { state.next += 1 }
            return state.next
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // Cancelled before this registers: the handler found nothing to resume, so resume here.
                let now = state.withLock { state -> Bool in
                    if condition(state.value) || Task.isCancelled { return true }
                    state.waiters[id] = Waiter(condition: condition, continuation: continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.continuation.resume()
        }
    }
}

/// One entry of a test's plan, in archive order.
enum Step: Sendable {
    case file([UInt8], Int, metadata: EntryMetadata = .init(), attribute: [UInt8]? = nil, hardLinked: Bool = false)
    case directory([UInt8], metadata: EntryMetadata)
    case link([UInt8], target: String)
    /// Another name for the file of step `to` (planned `hardLinked`).
    case hardLink([UInt8], to: Int)
    case hardLinkPath([UInt8], target: [UInt8])
    /// A file copy of the entry at `source` (`fileCopy(_:ofPath:metadata:tag:)`).
    case copy([UInt8], source: [UInt8], metadata: EntryMetadata)
    /// `addAttachments(toPath:)` with one attribute, `com.example.t`.
    case attachments([UInt8], attribute: [UInt8])
    case device([UInt8])

    static func file(_ path: String, _ index: Int, metadata: EntryMetadata = .init(), attribute: [UInt8]? = nil, hardLinked: Bool = false) -> Step {
        .file(Array(path.utf8), index, metadata: metadata, attribute: attribute, hardLinked: hardLinked)
    }

    static func directory(_ path: String, mode: UInt16, times: EntryTimes = EntryTimes()) -> Step {
        .directory(Array(path.utf8), metadata: EntryMetadata(mode: mode, times: times))
    }

    static func link(_ path: String, target: String) -> Step { .link(Array(path.utf8), target: target) }
    static func hardLink(_ path: String, to step: Int) -> Step { .hardLink(Array(path.utf8), to: step) }
    static func hardLinkPath(_ path: String, target: String) -> Step { .hardLinkPath(Array(path.utf8), target: Array(target.utf8)) }
    static func copy(_ path: String, of source: String, metadata: EntryMetadata = .init()) -> Step {
        .copy(Array(path.utf8), source: Array(source.utf8), metadata: metadata)
    }

    static func attachments(_ path: String, attribute: [UInt8]) -> Step { .attachments(Array(path.utf8), attribute: attribute) }
}

/// An attribute blob holding `com.example.t`.
func testAttribute(_ value: [UInt8]) -> [UInt8] {
    var blob = ExtendedAttributeBlob()
    blob.append(name: "com.example.t", value: value.span.bytes)
    return blob.bytes
}

/// Plans `steps` (every file's contents from `files`, by index), calling `afterFile` with each file's contents index
/// once it's planned.
func plan(
    _ steps: [Step], files: [[UInt8]], _ planner: inout Planner<GatedSource>, afterFile: ((Int) async -> Void)? = nil
) async throws(DiskError) {
    var tokens = Array(repeating: EntryToken.none, count: steps.count)
    for (index, step) in steps.enumerated() {
        switch step {
        case let .file(path, contents, metadata, attribute, hardLinked):
            let entry = try EntryPath(validating: path.span.bytes)
            tokens[index] = try await planner.file(
                entry, size: files[contents].count, contents: contents, metadata: metadata, attachments: attribute != nil, hardLinked: hardLinked, tag: index
            )
            if let attribute { try planner.addExtendedAttributes(testAttribute(attribute).span.bytes, to: tokens[index]) }
            await afterFile?(contents)
        case let .directory(path, metadata):
            try planner.directory(EntryPath(validating: path.span.bytes), metadata: metadata, tag: index)
        case let .link(path, target):
            try planner.symbolicLink(EntryPath(validating: path.span.bytes), target: Array(target.utf8).span.bytes, tag: index)
        case let .hardLink(path, to):
            try planner.hardLink(EntryPath(validating: path.span.bytes), to: tokens[to], tag: index)
        case let .hardLinkPath(path, target):
            try planner.hardLink(EntryPath(validating: path.span.bytes), toPath: EntryPath(validating: target.span.bytes), tag: index)
        case let .copy(path, source, metadata):
            try planner.fileCopy(EntryPath(validating: path.span.bytes), ofPath: EntryPath(validating: source.span.bytes), metadata: metadata, tag: index)
        case let .attachments(path, attribute):
            try planner.addAttachments(attributes: testAttribute(attribute).span.bytes, accessControlList: RawSpan(), toPath: EntryPath(validating: path.span.bytes), tag: index)
        case let .device(path):
            try planner.specialFile(EntryPath(validating: path.span.bytes), .characterDevice(0), tag: index)
        }
    }
}

/// Settings for a duplicates test.
func duplicateSettings(_ policy: DuplicatePolicy, writers: Int = 4, stops: Bool = false, progress: ExtractionProgress? = nil) -> ExtractionSettings {
    var settings = ExtractionSettings()
    settings.duplicates = policy
    settings.writers = writers
    settings.fileSystemWidth = min(writers, 4)
    settings.stopsOnFirstFailure = stops
    settings.progress = progress
    return settings
}

/// Runs `steps` into `destination`.
@discardableResult
func extract(_ steps: [Step], source: GatedSource, into destination: Destination, settings: ExtractionSettings) async throws -> ExtractionReport<DecodingFailure> {
    let files = source.files
    return try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
        try await plan(steps, files: files, &planner)
    }
}

/// Where an earlier file is when a later one at the same item is planned: forced, not left to the writers' timing.
enum Ordering: Sendable, CaseIterable, CustomTestStringConvertible {
    /// Still queued: every writer is held by a file at a gate until the whole plan is queued (the later supersedes it).
    case queued
    /// Being written: each file is planned once the one before it has started, which is held until the next file
    /// waits for an earlier job (Disk's ``ExtractionSettings/onJobWait``), starts, or is dropped (the later waits).
    case underWay
    /// Written: each file is planned once the one before it is done (the later's wait returns at once).
    case done

    var testDescription: String { "\(self)" }
}

/// Runs `steps` into `destination` with `ordering` forced. Under ``Ordering/queued``, as many files as writers come
/// first (`blockers/bN`, counted in the progress).
@discardableResult
func extract(
    _ steps: [Step], files: [[UInt8]], ordering: Ordering, into destination: Destination, settings: ExtractionSettings
) async throws -> ExtractionReport<DecodingFailure> {
    var all = files
    var gates: [Int: AsyncLatch] = [:]
    var blockers: [Step] = []
    // One gate per blocker: a latch has one waiter.
    switch ordering {
    case .queued:
        for writer in 0..<max(1, settings.writers) {
            gates[all.count] = AsyncLatch(count: 1)
            blockers.append(.file("blockers/b\(writer)", all.count))
            all.append([UInt8(writer)])
        }
    case .underWay:
        for index in files.indices {
            gates[index] = AsyncLatch(count: 1)
        }
    case .done:
        break
    }
    // Under `.underWay`, the file last planned is held at its gate until the next one has gone somewhere: a wait for an
    // earlier job (this observer: the held file is released, so the waiter sees it under way), a start, or a drop.
    let held = Mutex<Int?>(nil)
    let gateTable = gates
    let releaseHeld = { @Sendable in
        if let index = held.withLock({ $0.take() }) { gateTable[index]?.arrive() }
    }
    var settings = settings
    if ordering == .underWay {
        settings.onJobWait = { _ in releaseHeld() }
    }
    let source = GatedSource(all, gates: gates)
    let planned = all
    let writers = settings.writers
    return try await Extraction.run(into: destination, source: source, settings: settings) { (planner: inout Planner<GatedSource>) throws(DiskError) in
        try await plan(blockers, files: planned, &planner)
        try await plan(steps, files: planned, &planner) { index in
            switch ordering {
            case .queued: return
            case .underWay:
                // One writer: nothing can wait for the held file while it holds that writer.
                if writers <= 1 { releaseHeld() }
                // This file under way (or gone: a file dropped or failing in the planner is released without starting)
                // before the next is planned, and held until then. Any wait has released the held file already.
                await source.events.until { $0.started.contains(index) || $0.released.contains(index) }
                releaseHeld()
                held.withLock { $0 = source.wasReleased(index) ? nil : index }
            case .done:
                await source.events.until { $0.released.contains(index) }
            }
        }
        releaseHeld()
        for gate in gates.values {
            gate.arrive()
        }
    }
}

/// Whether the volume holding `directory` treats `first` and `second` as one name (both created exclusively, as the
/// planner's probe does), and whether each can be created there at all. Everything made is removed.
func volumeNames(_ first: [UInt8], _ second: [UInt8], in directory: String) -> (same: Bool, firstMade: Bool, secondMade: Bool) {
    func path(_ name: [UInt8]) -> [CChar] { (Array(directory.utf8) + [0x2F] + name + [0]).map { CChar(bitPattern: $0) } }
    let a = path(first), b = path(second)
    let made = open(a, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard made >= 0 else {
        let other = open(b, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        if other >= 0 {
            close(other)
            unlink(b)
        }
        return (false, false, other >= 0)
    }
    close(made)
    let other = open(b, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    let same = other < 0 && errno == EEXIST
    if other >= 0 {
        close(other)
        unlink(b)
    }
    unlink(a)
    return (same, true, same || other >= 0)
}

/// The items directly in `directory` (`._` AppleDouble files left out), by name.
func items(in directory: URL) throws -> [String: TreeItem] {
    try readTree(directory).filter { !$0.key.contains("/") && !$0.key.hasPrefix("._") }
}

/// An item listed by its name's bytes (`readTree`'s `String` keys merge canonically equivalent names: `K` and the
/// Kelvin sign, `豈` and its compatibility ideograph).
struct ListedItem {
    var name: [UInt8]
    var isDirectory: Bool
    /// A file's contents.
    var contents: [UInt8]?
}

/// The items directly in `directory` (`._` AppleDouble files left out), by `readdir`, names as bytes.
func listedItems(in directory: URL) -> [ListedItem] {
    let base = Array(directory.path(percentEncoded: false).utf8)
    guard let stream = opendir(base.map { CChar(bitPattern: $0) } + [0]) else { return [] }
    defer { closedir(stream) }
    var result: [ListedItem] = []
    while let entry = readdir(stream) {
        let name: [UInt8] = withUnsafePointer(to: entry.pointee.d_name) { tuple in
            let bytes = UnsafeRawPointer(tuple)
            return Array(UnsafeRawBufferPointer(start: bytes, count: strlen(bytes.assumingMemoryBound(to: CChar.self))))
        }
        if name == [0x2E] || name == [0x2E, 0x2E] || name.starts(with: [0x2E, 0x5F]) { continue }
        let path = (base + [0x2F] + name + [0]).map { CChar(bitPattern: $0) }
        var info = stat()
        guard lstat(path, &info) == 0 else { continue }
        var item = ListedItem(name: name, isDirectory: info.st_mode & S_IFMT == S_IFDIR)
        if info.st_mode & S_IFMT == S_IFREG {
            let descriptor = open(path, O_RDONLY)
            if descriptor >= 0 {
                var contents = [UInt8](repeating: 0, count: Int(info.st_size))
                let read = contents.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, 0) }
                close(descriptor)
                if read == contents.count { item.contents = contents }
            }
        }
        result.append(item)
    }
    return result
}

/// Nothing of the probe directory is left in `directory`.
func noProbeLeft(_ directory: URL) -> Bool {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
    return !names.contains { $0.hasPrefix(".probe.") }
}

/// The review's 30 name pairs (`~/Scratch/step7-review.noindex/probes/pairs.txt`), as code points.
let namePairs: [(label: String, first: [UInt32], second: [UInt32])] = [
    ("sigma-case", [0x03A3], [0x03C3]), ("sigma-final", [0x03C3], [0x03C2]), ("longs-s", [0x017F], [0x0073]),
    ("kelvin-k", [0x212A], [0x006B]), ("kelvin-K", [0x212A], [0x004B]), ("eszett-ss", [0x00DF], [0x0073, 0x0073]),
    ("capeszett-eszett", [0x1E9E], [0x00DF]), ("dotI-i", [0x0130], [0x0069]), ("dotI-i+dot", [0x0130], [0x0069, 0x0307]),
    ("cjkcompat-F900", [0xF900], [0x8C48]), ("varia-backtick", [0x1FEF], [0x0060]), ("greekq-semicolon", [0x037E], [0x003B]),
    ("cherokee-A0", [0x13A0], [0xAB70]), ("angstrom-A-ring", [0x212B], [0x00C5]), ("dz-title-lower", [0x01C5], [0x01C6]),
    ("hangul-pre-jamo", [0xD55C], [0x1112, 0x1161, 0x11AB]), ("fullwidth-A-a", [0xFF21], [0xFF41]),
    ("fullwidth-A-ascii", [0xFF21], [0x0041]), ("old-polish-o-u14", [0xA7C0], [0xA7C1]), ("glagolitic-u14", [0x2C2F], [0x2C5F]),
    ("vithkuqi-u14", [0x10570], [0x10597]), ("cyrillic-tje-u16", [0x1C89], [0x1C8A]), ("latin-A7CB-u16", [0xA7CB], [0x0264]),
    ("georgian-mtavruli-u11", [0x1C90], [0x10D0]), ("adlam-u9", [0x1E900], [0x1E922]), ("osage-u9", [0x104B0], [0x104D8]),
    ("combining-reorder", [0x0065, 0x0301, 0x0327], [0x0065, 0x0327, 0x0301]), ("e-acute-nfc-nfd", [0x00E9], [0x0065, 0x0301]),
    ("ohm-omega", [0x2126], [0x03C9]), ("micro-mu", [0x00B5], [0x03BC]),
    // The Disk review's: APFS folds case fully (lowercase alone misses these), HFS+ ignores some characters.
    ("ypogegrammeni-iota", [0x78, 0x0345], [0x78, 0x0399]), ("cyrillic-rounded-ve", [0x7A, 0x1C80], [0x5A, 0x0412]),
    ("greek-iota-subscript", [0x1F80], [0x1F08, 0x0399]), ("zero-width-joiner", [0x78, 0x200D, 0x79], [0x78, 0x79]),
    ("byte-order-mark", [0x78, 0xFEFF, 0x79], [0x78, 0x79]),
]

/// A name from code points, with `.t` after (as the review's probe made them).
func pairName(_ scalars: [UInt32]) -> [UInt8] {
    Array(String(String.UnicodeScalarView(scalars.map { Unicode.Scalar($0)! })).utf8) + Array(".t".utf8)
}

/// Every pair planned as two files in a directory of its own (plus, with `invalidUTF8`, two names that aren't UTF-8):
/// the extraction drops (`.keepFirst`) or replaces (`.keepLast`) exactly where the volume holding `root` makes one
/// item of the two, as an exclusive create there says.
func checkPairs(in root: URL, policy: DuplicatePolicy, invalidUTF8: Bool = false) async throws {
    let truth = root.appending(path: "truth")
    try FileManager.default.createDirectory(at: truth, withIntermediateDirectories: true)
    var pairs = namePairs.map { (label: $0.label, first: pairName($0.first), second: pairName($0.second)) }
    if invalidUTF8 { pairs.append(("invalid-utf8", Array("bad".utf8) + [0xFF], Array("bad".utf8) + [0xFE])) }
    let expected = pairs.map { volumeNames($0.first, $0.second, in: truth.path(percentEncoded: false)) }
    var steps: [Step] = []
    var files: [[UInt8]] = []
    for (index, pair) in pairs.enumerated() {
        for name in [pair.first, pair.second] {
            steps.append(.file(Array("p\(index)/".utf8) + name, files.count))
            files.append(Array("\(index):\(files.count)".utf8))
        }
    }
    let destination = try Destination(FilePath(root.appending(path: "out").path(percentEncoded: false)))
    defer { destination.close() }
    let report = try await extract(steps, source: GatedSource(files), into: destination, settings: duplicateSettings(policy))
    #expect(report.duplicatesDropped == expected.count { $0.same }, "\(report.failures)")
    for (index, pair) in pairs.enumerated() {
        let found = listedItems(in: root.appending(path: "out/p\(index)"))
        let truth = expected[index]
        if truth.same {
            #expect(found.count == 1, "\(pair.label): \(found.map(\.name))")
            let kept = policy == .keepLast ? 2 * index + 1 : 2 * index
            #expect(found.first?.contents == files[kept], "\(pair.label)")
        } else {
            #expect(found.count == (truth.firstMade ? 1 : 0) + (truth.secondMade ? 1 : 0), "\(pair.label): \(found.map(\.name))")
        }
    }
    #expect(noProbeLeft(root.appending(path: "out")))
}

/// The plan's collision cases, each in a directory of its own: (a) one path twice; (b) `Readme.txt` then `README.txt`;
/// (c) `é.txt` composed then decomposed; (d) `Docs/a.txt` then `docs/b.txt`; (e) a file `data` then `DATA/x.txt`; (f)
/// `DATA/x.txt` then a file `data`. What's expected follows from what the volume holding `root` says of each pair of
/// names; `ordering` says where each earlier file is when the later one is planned.
func checkCollisionCases(in root: URL, policy: DuplicatePolicy, ordering: Ordering, writers: Int = 4) async throws {
    let truth = root.appending(path: "truth")
    try FileManager.default.createDirectory(at: truth, withIntermediateDirectories: true)
    let truthPath = truth.path(percentEncoded: false)
    let composed = Array("\u{E9}.txt".utf8), decomposed = Array("e\u{301}.txt".utf8)
    let folds = (
        a: true, b: volumeNames(Array("Readme.txt".utf8), Array("README.txt".utf8), in: truthPath).same,
        c: volumeNames(composed, decomposed, in: truthPath).same, d: volumeNames(Array("Docs".utf8), Array("docs".utf8), in: truthPath).same,
        e: volumeNames(Array("data".utf8), Array("DATA".utf8), in: truthPath).same
    )
    let steps: [Step] = [
        .file("a/x.txt", 0), .file("a/x.txt", 1),
        .file("b/Readme.txt", 2), .file("b/README.txt", 3),
        .file(Array("c/".utf8) + composed, 4), .file(Array("c/".utf8) + decomposed, 5),
        .file("d/Docs/a.txt", 6), .file("d/docs/b.txt", 7),
        .file("e/data", 8), .file("e/DATA/x.txt", 9),
        .file("f/DATA/x.txt", 10), .file("f/data", 11),
    ]
    let files = (0..<12).map { Array("contents \($0)".utf8) }
    let blockers = ordering == .queued ? writers : 0
    let progress = ExtractionProgress(expectedEntries: 12 + blockers, expectedBytes: files.reduce(0) { $0 + $1.count } + blockers)
    let destination = try Destination(FilePath(root.appending(path: "out").path(percentEncoded: false)))
    defer { destination.close() }
    let report = try await extract(steps, files: files, ordering: ordering, into: destination, settings: duplicateSettings(policy, writers: writers, progress: progress))
    let out = root.appending(path: "out")
    // Pairs of files: one item (the first's or the last's contents), or two.
    let fileCases = [("a", folds.a, 0), ("b", folds.b, 2), ("c", folds.c, 4)]
    for (name, fold, first) in fileCases {
        let found = listedItems(in: out.appending(path: name))
        if fold {
            #expect(found.count == 1, "\(name): \(found.map(\.name))")
            #expect(found.first?.contents == files[policy == .keepLast ? first + 1 : first], "\(name)")
        } else {
            #expect(found.count == 2, "\(name): \(found.map(\.name))")
        }
    }
    // (d): merged into the first directory, or two.
    let directoryItems = listedItems(in: out.appending(path: "d"))
    #expect(directoryItems.count == (folds.d ? 1 : 2), "\(directoryItems.map(\.name))")
    #expect(listedItems(in: out.appending(path: "d/Docs")).contains { $0.name == Array("a.txt".utf8) && $0.contents == files[6] })
    #expect(listedItems(in: out.appending(path: "d/docs")).contains { $0.name == Array("b.txt".utf8) && $0.contents == files[7] })
    // (e), (f): a file and a directory never replace each other.
    let eItems = listedItems(in: out.appending(path: "e")), fItems = listedItems(in: out.appending(path: "f"))
    if folds.e {
        #expect(eItems.count == 1 && eItems.first?.contents == files[8], "\(eItems)")
        #expect(fItems.count == 1 && fItems.first?.isDirectory == true, "\(fItems)")
        #expect(listedItems(in: out.appending(path: "f/DATA")).first?.contents == files[10])
    } else {
        #expect(eItems.count == 2 && fItems.count == 2)
    }
    // The counts: dropped, replaced, or failed without stopping.
    let fileFolds = fileCases.count { $0.1 }
    let kindFolds = folds.e ? 2 : 0
    switch policy {
    case .keepFirst:
        #expect(report.duplicatesDropped == fileFolds + kindFolds && report.failures.isEmpty, "\(report.failures)")
    case .keepLast:
        #expect(report.duplicatesDropped == fileFolds && report.failures.count == kindFolds, "\(report.failures)")
    case .fail:
        #expect(report.duplicatesDropped == 0 && report.failures.count == fileFolds + kindFolds, "\(report.failures)")
    }
    if folds.e, policy != .keepFirst {
        #expect(report.failures.contains { $0.path == "e/DATA/x.txt" && $0.error == .disk(.notADirectory("e/DATA")) }, "\(report.failures)")
        #expect(report.failures.contains { $0.path == "f/data" && $0.error == .disk(.exists("f/data")) }, "\(report.failures)")
    }
    // Every entry done, dropped and failed ones included.
    #expect(progress.entries == 12 + blockers && progress.fractionCompleted == 1)
    #expect(noProbeLeft(out))
}
