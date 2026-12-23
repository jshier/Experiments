import Bytes
import Disk
import Synchronization

// An archive made of others, each in a folder of its own (an installer package's payloads; an `.msi`'s cabinets, archives in an
// archive later): one archive to everything above, each part read by the reader of its format.

/// What ``CompositeReading`` tells the reader of one of its parts: that it extracts beside others, into a folder of its own.
struct ArchivePart: Sendable {
    /// With a selection: the whole archive's, asked about the part's entries by their names in the whole.
    var filter: SelectionFilter?
    /// The bytes put in the progress's totals for the part, which its exact totals replace.
    var countedBytes: Int
    /// Whether the part's entry for its root describes its folder (its mode, its times).
    var describesFolder: Bool
}

/// The parts whose entries couldn't all be listed, by their numbers: found by listing, and an archive's problems from then on. The
/// opened archive's, so every use of it says them.
package final class PartFailures: Sendable {
    private let failures = Mutex<[Int: ArchiveFailure]>([:])

    package init() {}

    var all: [ArchiveFailure] { failures.withLock { list in list.sorted { $0.key < $1.key }.map(\.value) } }
    var numbers: Set<Int> { failures.withLock { Set($0.keys) } }

    func set(_ failure: ArchiveFailure?, of number: Int) {
        failures.withLock { $0[number] = failure }
    }
}

/// Several archives as one: each part's entries under a folder, extracted, listed, checked, and read by the part's own reader.
///
/// **Each part is an extraction of its own**, into its folder beneath the one destination (Disk's `Destination.beneath(_:)`), so
/// nothing that identifies entries within an archive (a cpio's inodes, a path claimed twice) reaches from one part to another, and
/// the parts' memory is one part's: they run one after another, each on every core.
///
/// The whole keeps one progress (each part's estimate counted before the first starts, then replaced by its exact totals), one
/// staging folder (the destination's), one quarantine, and one selection, matched against names in the whole.
///
/// A part's reader honours ``ArchiveOptions/part``: ``AppleReading`` does. A part at the top (an empty folder: what's in no other
/// part) comes first, and its reader needs only its catalog without decoding the rest (XAR's).
struct CompositeReading: ArchiveReading {
    /// One of the archives.
    struct Part: Sendable {
        /// Its folder, normalized as ``ArchivePath`` normalizes names; empty for the whole's top.
        var folder: [UInt8]
        var reading: any ArchiveReading
        /// The bytes its files are taken to hold until it's walked; 0 when its reader counts them itself (it knows them).
        var estimatedByteCount = 0
    }

    let format: ArchiveFormat
    let parts: [Part]
    /// What's wrong with parts that couldn't be opened (their folders are made, empty).
    let unopened: [ArchiveFailure]
    /// The parts whose listing failed.
    let listingFailures: PartFailures
    var problems: [ArchiveFailure] { unopened + listingFailures.all }
    /// Calls its argument with the path of everything in the part at the top but the parts' folders.
    let forEachTopPath: @Sendable ((RawSpan) -> Void) -> Void
    /// Ends the use of what the parts share.
    let end: @Sendable () -> Void

    func close() {
        for part in parts { part.reading.close() }
        end()
    }

    // MARK: Extracting

    /// Each part into its folder, one after another.
    ///
    /// - A part that couldn't be opened stops a whole extraction that stops at the first failure, before anything is written. A
    ///   selection it may hold something of is written all the same, with the part among the failures.
    /// - A part whose folder is another's as the volume compares names (`App.pkg` and `app.pkg`), or is in another's or holds one,
    ///   isn't extracted: a failure (a problem, with ``ArchiveOptions/leavesProblems``) that never stops the rest.
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        let filter = options.selection.map(SelectionFilter.init)
        // Of a selection, those of parts it may match.
        let problems = options.leavesProblems ? [] : unopened.filter { options.selection?.mayMatch(beneath: Array($0.path.utf8)) ?? true }
        // (Before anything's written, as a set's problems are: ``SetReading``.)
        if options.disk.stopsOnFirstFailure, options.selection == nil, let problem = problems.first { throw problem.error }
        let shortfallsBefore = destination.shortfalls
        let places = PartPlaces(parts, stripped: options.disk.strippedComponents, forEachTopPath: forEachTopPath)
        var chosen: [Int] = []
        chosen.reserveCapacity(parts.count)
        for (number, part) in parts.enumerated() {
            if part.folder.isEmpty {
                if let filter { try await claim(part.reading.catalog(options: options.contentOptions), in: filter) }
            } else if options.selection.map({ $0.mayMatch(beneath: part.folder) }) == false {
                continue
            }
            chosen.append(number)
        }
        options.disk.progress?.addExpected(entries: 0, bytes: chosen.reduce(0) { $0.addingSaturating(parts[$1].estimatedByteCount) })
        options.disk.progress?.setStage(.extracting)
        var summary = ArchiveSummary()
        summary.leavesPartsOut = !unopened.isEmpty
        // The parts left out: none of them stands in another's way.
        var leftOut: Set<Int> = []
        for (position, number) in chosen.enumerated() {
            let part = parts[number]
            if !part.folder.isEmpty, let filter, filter.isComplete {
                // Every selector has its entry: the parts left hold nothing else of the selection. (The top's entries were claimed
                // before it's extracted.)
                options.disk.progress?.addExpected(entries: 0, bytes: -chosen[position...].reduce(0) { $0.addingSaturating(parts[$1].estimatedByteCount) })
                break
            }
            if let why = places.problem(of: number, in: destination, written: { !leftOut.contains($0) && chosen[..<position].contains($0) }) {
                leftOut.insert(number)
                let failure = ArchiveFailure(path: String(decoding: part.folder, as: UTF8.self), error: .disk(.refused(why)))
                if options.leavesProblems { summary.problems.append(failure) } else { summary.failures.append(failure) }
                summary.leavesPartsOut = true
                options.disk.progress?.addExpected(entries: 0, bytes: -part.estimatedByteCount)
                continue
            }
            var partOptions = options
            // The last one's end is the whole's: its passes after the writers are the finishing.
            partOptions.disk.setsStage = position == chosen.count - 1
            do throws(ArchiveError) {
                try await summary.add(extract(part, into: destination, filter: filter, options: partOptions), beneath: part.folder)
            } catch {
                if error.isCancellation || options.disk.stopsOnFirstFailure { throw error }
                summary.failures.append(ArchiveFailure(path: String(decoding: part.folder, as: UTF8.self), error: error))
            }
        }
        summary.failures += problems
        summary.shortfalls = destination.shortfalls - shortfallsBefore
        summary.unmatched = filter?.unmatched ?? []
        // (A last part left out, or not needed, set no stage.)
        options.disk.progress?.setStage(.finishing)
        return summary
    }

    /// `path` less its first `count` components, and how many of those are left to strip within it.
    @_lifetime(copy path)
    fileprivate static func stripping(_ count: Int, from path: RawSpan) -> (folder: RawSpan, left: Int) {
        var start = 0, left = max(0, count)
        while left > 0, start < path.byteCount {
            while start < path.byteCount, path.byte(at: start) != 0x2F { start += 1 }
            start = min(path.byteCount, start + 1)
            left -= 1
        }
        return (path.extracting(start..<path.byteCount), left)
    }

    /// `path` itself when there's nothing to strip: no copy.
    fileprivate static func stripping(_ count: Int, from path: [UInt8]) -> [UInt8] {
        count <= 0 ? path : [UInt8](copying: stripping(count, from: path.span.bytes).folder)
    }

    /// One part into its folder.
    private func extract(
        _ part: Part, into destination: Destination, filter: SelectionFilter?, options: ArchiveOptions
    ) async throws(ArchiveError) -> ArchiveSummary {
        var options = options
        // (Its reader chooses among its own entries.)
        if part.folder.isEmpty { return try await part.reading.extract(into: destination, options: options) }
        options.selection = nil
        // Components are stripped from names in the whole: the folder's first.
        let folder = Self.stripping(options.disk.strippedComponents, from: part.folder)
        options.disk.strippedComponents = Self.stripping(options.disk.strippedComponents, from: part.folder.span.bytes).left
        filter?.folder = part.folder
        options.part = ArchivePart(filter: filter, countedBytes: part.estimatedByteCount, describesFolder: !folder.isEmpty)
        let target = try rethrowing(as: { ArchiveError.disk($0) }) { () throws(DiskError) in
            folder.isEmpty ? try destination.reopened(with: destination.options) : try destination.beneath(EntryPath(validating: folder.span.bytes))
        }
        var isUnused = false
        defer {
            // Nothing of the selection was in it: no folder for it either.
            if !folder.isEmpty, let path = try? EntryPath(validating: folder.span.bytes) {
                destination.finish(target, at: path, removingUnused: isUnused)
            } else {
                target.close()
            }
        }
        let summary = try await part.reading.extract(into: target, options: options)
        isUnused = filter != nil && summary.entries == 0
        return summary
    }

    /// The entries of the part at the top, its `catalog`'s, claimed in `filter` as a walk of the whole would claim them (the parts' folders are
    /// theirs to claim).
    private func claim(_ catalog: ArchiveCatalog, in filter: SelectionFilter) {
        let folders = Set(parts.map(\.folder))
        for item in catalog {
            if item.kind == .directory, folders.contains([UInt8](copying: item.path.bytes)) { continue }
            let kind: FilteredEntryKind = switch item.kind {
            case .file: .file
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            case .hardLink: .hardLink
            case .other: .other
            }
            _ = filter.selects(item.path.bytes, kind: kind, linkTarget: item.linkTarget?.bytes, ordinal: item.index)
        }
    }

    // MARK: Verifying

    /// Every part checked: each one's failures, or the failure that stopped it, under its folder.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        var failures: [ArchiveFailure] = []
        for part in parts {
            do throws(ArchiveError) {
                failures += try await part.reading.verify(options: options).map { ArchiveFailure(path: Self.path($0.path, beneath: part.folder), error: $0.error) }
            } catch {
                if error.isCancellation { throw error }
                failures.append(ArchiveFailure(path: String(decoding: part.folder, as: UTF8.self), error: error))
            }
        }
        return failures + unopened
    }

    /// `path` of a part's, in the whole.
    fileprivate static func path(_ path: String, beneath folder: [UInt8]) -> String {
        let folder = String(decoding: folder, as: UTF8.self)
        return folder.isEmpty ? path : path.isEmpty ? folder : folder + "/" + path
    }

    // MARK: Listing and reading

    /// Every part's entries under its folder, the parts in order: each folder's own item is its part's entry for its root, or one
    /// made for it. A part whose walk fails gives what it listed until then, and is among ``problems`` from then on.
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        try await catalog(of: parts.indices, options: options)
    }

    private func catalog(of numbers: some Sequence<Int>, options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        var catalog = ArchiveCatalog()
        catalog.adopt(options)
        var partOptions = options
        partOptions.feed = nil
        partOptions.feeder = nil
        let folders = Set(parts.map(\.folder))
        for number in numbers {
            let interrupted = InterruptedCatalog()
            partOptions.interrupted = interrupted
            let rows: ArchiveCatalog
            do throws(ArchiveError) {
                rows = try await parts[number].reading.catalog(options: partOptions)
                listingFailures.set(nil, of: number)
            } catch {
                if error.isCancellation || parts[number].folder.isEmpty { throw error }
                rows = interrupted.catalog
                listingFailures.set(ArchiveFailure(path: String(decoding: parts[number].folder, as: UTF8.self), error: error), of: number)
            }
            catalog.append(rows, of: number, beneath: parts[number].folder, leavingOut: parts[number].folder.isEmpty ? folders : [])
        }
        return catalog
    }

    /// The items chosen in the whole's catalog (of a selection, only the parts it may match are listed), then each part's read by
    /// its own reader, by location.
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        var result = ContentReadResult()
        let catalog: ArchiveCatalog
        let selected: (indices: [Int], unmatched: [ArchivePath])
        switch request.entries {
        case let .items(_, of):
            catalog = of
            selected = ContentSelection.indices(for: request, in: of)
        case let .selection(selection):
            let needed = parts.indices.filter { parts[$0].folder.isEmpty || selection.mayMatch(beneath: parts[$0].folder) }
            var listed = try await self.catalog(of: needed, options: options)
            var found = ContentSelection.indices(for: request, in: listed)
            // A link may lead into a part not listed, and so may a path that names nothing: decided on the whole.
            if needed.count < parts.count, !found.unmatched.isEmpty || found.indices.contains(where: { listed.kinds[$0] == .symbolicLink || listed.kinds[$0] == .hardLink }) {
                listed = try await self.catalog(options: options)
                found = ContentSelection.indices(for: request, in: listed)
                result.catalog = listed
            } else if needed.count == parts.count {
                result.catalog = listed
            }
            (catalog, selected) = (listed, found)
        }
        result.unmatched = selected.unmatched.map { UnmatchedSelector(selector: $0) }
        guard !selected.indices.isEmpty else { return result }
        // Each part's reader gets the whole's catalog (its items are the ones the sink gets) with the locations it made.
        let (located, numbers) = catalog.takingPartNumbers()
        var bytes = 0
        var chosen: [Int: [Int]] = [:]
        for index in selected.indices {
            chosen[numbers[index], default: []].append(index)
            bytes = bytes.addingSaturating(catalog[index].size ?? 0)
        }
        var rest = ContentRequest(.items([], of: located), range: request.range, occurrence: request.occurrence, followsLinks: false)
        // A part known to be damaged last: reading it may throw, and the others' items are given by then.
        let damaged = listingFailures.numbers
        for (number, var indices) in chosen.sorted(by: { (damaged.contains($0.key) ? 1 : 0, $0.key) < (damaged.contains($1.key) ? 1 : 0, $1.key) }) {
            guard parts.indices.contains(number) else { throw .invalidRequest("an item of no part of the archive") }
            // Items with no place of their own (a folder made for its part; a cpio name whose data another name carries).
            for index in indices where located.locations[index].primary < 0 {
                if ContentFlow.giveEntryWithoutBytes(
                    begin: { sink.begin(located[index]) }, check: { .noContents }, end: { (check: ContentCheck<ArchiveError>) in sink.end(located[index], verification: Verification(check) { $0 }) }
                ) {
                    result.stoppedEarly = true
                    return result
                }
            }
            indices.removeAll { located.locations[$0].primary < 0 }
            if indices.isEmpty { continue }
            rest.entries = .items(indices, of: located)
            let part = try await parts[number].reading.read(rest, options: options, into: &sink)
            // (An indexed reader sets the totals to its own items'.)
            options.progress?.setExpected(entries: selected.indices.count, bytes: bytes)
            if part.stoppedEarly {
                result.stoppedEarly = true
                return result
            }
        }
        return result
    }
}

/// Where the parts of an archive go in a destination: whether a part's folder is another's, is in one, or holds one, or holds something of
/// the part at the top, as the volume compares names.
///
/// Folded names say which may be (``CaseFolding``: by their hashes, so nothing is kept a name), once for the archive; there are almost
/// never any. The volume says whether they are, as each part's turn comes. (A dictionary of folded paths cost 22 allocations a part.)
private struct PartPlaces {
    /// A part that may go where something else does.
    private struct Meeting {
        let part: Int
        /// The other part, or `nil` for `item`, one of the top's.
        let other: Int?
        var item: [UInt8] = []
        /// How many folders of each path name the place: all of one, or as many of the other's.
        let depth: Int
    }

    private let parts: [CompositeReading.Part]
    /// The components every name loses (``ExtractionSettings/strippedComponents``).
    private let stripped: Int
    private var meetings: [Meeting] = []

    init(_ parts: [CompositeReading.Part], stripped: Int, forEachTopPath: ((RawSpan) -> Void) -> Void) {
        self.parts = parts
        self.stripped = stripped
        // The parts' own folders, by their folded paths' hashes: the first of each.
        var own: [UInt64: Int32] = Dictionary(minimumCapacity: parts.count)
        var found: [Meeting] = []
        for (number, part) in parts.enumerated() {
            Self.forEachFolder(of: CompositeReading.stripping(stripped, from: part.folder.span.bytes).folder, itself: true) { hash, depth, isWhole in
                guard isWhole else { return }
                if let first = own[hash] { found.append(Meeting(part: number, other: Int(first), depth: depth)) } else { own[hash] = Int32(number) }
            }
        }
        for (number, part) in parts.enumerated() {
            Self.forEachFolder(of: CompositeReading.stripping(stripped, from: part.folder.span.bytes).folder, itself: false) { hash, depth, _ in
                // One in the other: whichever comes later is the one left out.
                guard let holder = own[hash].map(Int.init), holder != number else { return }
                found.append(Meeting(part: max(number, holder), other: min(number, holder), depth: depth))
            }
        }
        forEachTopPath { path in
            let path = CompositeReading.stripping(stripped, from: path).folder
            Self.forEachFolder(of: path, itself: false) { hash, depth, _ in
                guard let number = own[hash].map(Int.init) else { return }
                found.append(Meeting(part: number, other: nil, item: [UInt8](copying: path), depth: depth))
            }
        }
        meetings = found
    }

    /// Calls `body` with each folder `path` is in, from the top, then with itself if asked: its folded path's hash, and its depth.
    private static func forEachFolder(of path: RawSpan, itself: Bool, _ body: (_ hash: UInt64, _ depth: Int, _ isWhole: Bool) -> Void) {
        guard path.byteCount > 0 else { return }
        // Unsafe: the path's bytes, folded and hashed within the call.
        path.withUnsafeBytes { bytes in
            unsafe CaseFolding.withFolded(bytes) { folded, _ in
                // FNV-1a: a meeting it makes up is the volume's to deny.
                var hash: UInt64 = 0xCBF2_9CE4_8422_2325
                var depth = 1
                for unsafe byte in unsafe folded {
                    if byte == 0x2F {
                        body(hash, depth, false)
                        depth += 1
                    }
                    hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3
                }
                if itself { body(hash, depth, true) }
            }
        }
    }

    /// `path`'s first `depth` components.
    private static func first(_ depth: Int, of path: [UInt8]) -> [UInt8] {
        var left = depth
        for index in path.indices where path[index] == 0x2F {
            left -= 1
            if left == 0 { return Array(path[..<index]) }
        }
        return path
    }

    /// Why part `number` can't go in its folder, given the parts already written (`written`): another part's folder is there, or something of
    /// the top's. `nil`: it can.
    func problem(of number: Int, in destination: Destination, written: (Int) -> Bool) -> String? {
        for meeting in meetings where meeting.part == number {
            if let other = meeting.other, !written(other) { continue }
            let folder = CompositeReading.stripping(stripped, from: parts[number].folder)
            let other = meeting.other.map { CompositeReading.stripping(stripped, from: parts[$0].folder) } ?? meeting.item
            let place = Self.first(meeting.depth, of: folder), otherPlace = Self.first(meeting.depth, of: other)
            guard place == otherPlace || isSame(place, otherPlace, in: destination) else { continue }
            let name = String(decoding: meeting.other.map { parts[$0].folder } ?? other, as: UTF8.self)
            if meeting.other == nil { return "“\(name)” goes in the same place" }
            if place.count == folder.count, otherPlace.count == other.count { return "on this volume it’s the same place as “\(name)”" }
            return place.count == folder.count ? "“\(name)” is in it" : "it’s in “\(name)”, another part’s place"
        }
        return nil
    }

    private func isSame(_ first: [UInt8], _ second: [UInt8], in destination: Destination) -> Bool {
        guard let first = try? EntryPath(validating: first.span.bytes), let second = try? EntryPath(validating: second.span.bytes) else { return false }
        return destination.isSameFolder(first, second)
    }
}

private extension ArchiveSummary {
    /// Adds what the part in `folder` came to. (Not its shortfalls, counted by the destination they share, or its top-level names.)
    mutating func add(_ part: ArchiveSummary, beneath folder: [UInt8]) {
        entries += part.entries
        files += part.files
        directories += part.directories
        symbolicLinks += part.symbolicLinks
        hardLinks += part.hardLinks
        fileBytes = fileBytes.addingSaturating(part.fileBytes)
        failures += part.failures.map { ArchiveFailure(path: CompositeReading.path($0.path, beneath: folder), error: $0.error) }
        duplicatesDropped += part.duplicatesDropped
        seconds += part.seconds
        // (The first part's as they are: merged into an empty dictionary, it grew four times.)
        if phaseSeconds.isEmpty { phaseSeconds = part.phaseSeconds } else { phaseSeconds.merge(part.phaseSeconds, uniquingKeysWith: +) }
    }
}

extension EntrySelection {
    /// Whether an entry beneath `folder` can match, or the folder itself: `false` only when none can.
    func mayMatch(beneath folder: [UInt8]) -> Bool {
        // A glob can match anywhere; a name that folds case or has more than one normalization form isn't compared by its bytes.
        guard !matchesAll, globs == nil, !caseInsensitive, folder.allSatisfy({ $0 < 0x80 }) else { return true }
        return selectors.indices.contains { index in
            literalForms(ofSelector: index).contains { form in
                let path = [UInt8](copying: form.bytes)
                let shorter = min(path.count, folder.count)
                guard path.prefix(shorter).elementsEqual(folder.prefix(shorter)) else { return false }
                if path.count == folder.count { return true }
                return path.count > shorter ? path[shorter] == 0x2F : scope == .subtrees && folder[shorter] == 0x2F
            }
        }
    }
}

// MARK: Locations of a part's items in the whole's catalog

private extension ArchiveCatalog {
    /// A part's number in its items' locations: above any offset or index.
    static let partShift = 48

    /// Appends `rows`, part `number`'s catalog, named beneath `folder`: the part's entry for its root takes the folder's name, and one is
    /// made for a part without it. Folders in `folders` are left out: each is its own part's.
    mutating func append(_ rows: ArchiveCatalog, of number: Int, beneath folder: [UInt8], leavingOut folders: Set<[UInt8]>) {
        if !folder.isEmpty, !rows.indices.contains(where: { rows.path(at: $0).count == 0 && rows.kinds[$0] == .directory }) {
            append(
                name: folder, kind: .directory, size: 0, storedSize: nil, modificationTime: nil, mode: nil, linkTarget: [UInt8]?.none,
                isEncrypted: false, location: ArchiveItem.Location(primary: -1 - number)
            )
        }
        func whole(_ path: borrowing RawSpan, into name: inout [UInt8]) {
            name.removeAll(keepingCapacity: true)
            name.append(contentsOf: folder)
            if !folder.isEmpty, path.byteCount > 0 { name.append(0x2F) }
            name.append(copying: path)
        }
        var name: [UInt8] = [], target: [UInt8] = []
        for item in rows {
            whole(item.path.bytes, into: &name)
            if item.kind == .directory, folders.contains(name) { continue }
            if let link = item.linkTarget {
                // A hard link's is a path in its archive; a symbolic link's is as stored.
                if item.kind == .hardLink { whole(link.bytes, into: &target) } else { target = [UInt8](copying: link.bytes) }
            }
            var location = item.location
            location.primary = location.primary < 0 ? -1 - number : location.primary | number << Self.partShift
            append(
                name: name, kind: item.kind, size: item.size, storedSize: item.storedSize, modificationTime: item.modificationTime, mode: item.mode,
                linkTarget: item.linkTarget == nil ? nil : target, isEncrypted: item.isEncrypted, location: location,
                // A cluster is one part's: components number their files alike.
                hardLinkCluster: rows.hardLinkClusters[item.index].map { $0 ^ UInt64(number) << UInt64(Self.partShift) }
            )
        }
    }

    /// This catalog with the locations its parts' readers made, and the number of each item's part.
    func takingPartNumbers() -> (ArchiveCatalog, numbers: [Int]) {
        var catalog = self
        var numbers: [Int] = []
        numbers.reserveCapacity(count)
        catalog.changeLocations { location in
            if location.primary < 0 {
                numbers.append(-1 - location.primary)
                location.primary = -1
            } else {
                numbers.append(location.primary >> Self.partShift)
                location.primary &= 1 << Self.partShift - 1
            }
        }
        return (catalog, numbers)
    }
}
