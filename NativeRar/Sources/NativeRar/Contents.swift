public import Bytes
internal import Disk

extension RarArchive {
    /// Reads the entries at `indices` (positions in ``entries``, any order, each once) within `range`, giving each
    /// entry's start, its bytes in pieces, and its end with its check to the three bodies.
    ///
    /// Entries come in archive order, the order their data is decoded: each solid stream is decoded once, from its start
    /// up to its last selected entry (its unselected files before that decoded and dropped); a stream with nothing
    /// selected isn't touched, and reading ends after the last selected entry. A stored file is read from the volumes,
    /// from the range's start. A file copy gives its source's data, checked as its source's (as
    /// ``contents(of:maximumDictionarySize:)`` does): a source in a solid stream is decoded once in the pass and kept for
    /// its copies (up to 64 MiB kept at once; past that, copies' sources are decoded by one reader beside the pass). A
    /// directory, a symbolic link, and a hard link give no bytes (their end says ``ContentCheck/noContents``). A file
    /// split across volumes continues across them.
    ///
    /// `.skipEntry` from `begin` or `piece` ends that entry (its end says ``ContentCheck/skipped``; a solid stream goes on
    /// decoding, dropping, when later entries need it); `.stop` from any body ends the read at once.
    ///
    /// An entry's end says ``ContentCheck/checked`` when its bytes were decoded to its end and match its CRC-32 or
    /// BLAKE2sp hash (MAC'd with the password's hash key where the record says so), ``ContentCheck/failed(_:)`` when
    /// they don't (RAR 1.5–4.x: ``RarError/passwordIncorrect(_:)`` while the password isn't proven, as nothing tells a
    /// wrong password from damage before), ``ContentCheck/partialRange`` when the range ended before the entry did, and
    /// ``ContentCheck/disabled`` when `verifies` is false.
    ///
    /// What the decoder produced past a file's stated size (``Overrun``, which its checksum covers) is given after the
    /// size's bytes in a whole read (`range` `nil`) once that check matches (or with `verifies` false), as
    /// ``contents(of:maximumDictionarySize:)`` returns it. A range is of the stated size's bytes: it never reaches the
    /// overrun.
    ///
    /// - Parameters:
    ///   - indices: Positions in ``entries``.
    ///   - range: The bytes of each entry to give, within its stated size (`nil`: all, the overrun included).
    ///   - verifies: Whether to check entries' checksums.
    ///   - maximumDictionarySize: The largest dictionary a stream may need (as
    ///     ``RarExtractionOptions/maximumDictionarySize``).
    ///   - begin: Given an entry's index before its bytes.
    ///   - piece: Given the entry's bytes within `range`, in order, in pieces of up to 1 MiB.
    ///   - end: Given the entry's index and its check after its bytes.
    /// - Returns: `true` if a body stopped the read.
    /// - Throws: As ``contents(of:maximumDictionarySize:)`` does, before anything of the entry is given where the
    ///   failure can be known before decoding (a missing or wrong RAR5 password, an unsupported method, a dictionary past
    ///   `maximumDictionarySize`, a solid stream broken before the entry); a decoding error once it's begun; and
    ///   ``RarError/cancelled`` when the task is cancelled (checked between entries and every 1 MiB).
    /// - Precondition: Every index is a position in ``entries``.
    public func readContents(
        at indices: some Collection<Int>, range: Range<Int>? = nil, verifies: Bool = true, maximumDictionarySize: UInt64 = 4 << 30,
        begin: (Int) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, ContentCheck<RarError>) -> ContentFlow
    ) throws(RarError) -> Bool {
        try readContents(
            at: indices, range: range, verifies: verifies, maximumDictionarySize: maximumDictionarySize, probe: nil,
            begin: begin, piece: piece, end: end
        )
    }

    /// ``readContents(at:range:verifies:maximumDictionarySize:begin:piece:end:)`` counting what the decoders produce
    /// in `probe` (for tests: a solid stream decoded once), keeping at most `heldLimit` bytes of copies' sources.
    package func readContents(
        at indices: some Collection<Int>, range: Range<Int>? = nil, verifies: Bool = true, maximumDictionarySize: UInt64 = 4 << 30,
        probe: ExtractionProbe?, heldLimit: Int = ArchiveStorage.heldLimit,
        begin: (Int) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, ContentCheck<RarError>) -> ContentFlow
    ) throws(RarError) -> Bool {
        let count = storage.catalog.count
        guard !indices.isEmpty else { return false }
        var plan = ContentPlan(count: count, range: range, verifies: verifies)
        for index in indices {
            precondition(index >= 0 && index < count, "an entry's index is a position in `entries`")
            plan.flags[index] |= ContentPlan.selected
            plan.last = max(plan.last, index)
        }
        plan.resolveCopies(storage, heldLimit: heldLimit)
        plan.markStreams(storage)
        // From the first entry decoded: a selected one, or the start of its stream.
        let first = plan.flags.firstIndex { $0 != 0 } ?? plan.last
        return try storage.readContents(
            plan, from: first, maximumDictionarySize: maximumDictionarySize, probe: probe, heldLimit: heldLimit,
            begin: begin, piece: piece, end: end
        )
    }
}

/// Which entries a contents read selects, and which it decodes only for the selected ones after them in their solid
/// streams (their files before them, copies' sources).
struct ContentPlan {
    static let selected: UInt8 = 1
    /// A file of a solid stream that a selected file (or copy's source) at or after it needs decoded.
    static let needed: UInt8 = 2
    /// A selected file (or copy's source) of a solid stream comes after it: its stream goes on past it.
    static let continues: UInt8 = 4
    /// A solid stream's file that selected copies copy: decoded whole and kept for them where it fits.
    static let copied: UInt8 = 8

    /// A selected copy's source when it isn't a file (``copies``): the copy gives nothing.
    static let notAFile = -1

    var flags: [UInt8]
    var last = -1
    let range: Range<Int>?
    let verifies: Bool
    /// Each selected file copy's source (an earlier entry), or ``notAFile``; a copy whose source is missing isn't here.
    var copies: [Int: Int] = [:]
    /// How many selected copies each solid stream file marked ``copied`` has.
    var copyCounts: [Int: Int] = [:]

    init(count: Int, range: Range<Int>?, verifies: Bool) {
        flags = [UInt8](repeating: 0, count: count)
        self.range = range
        self.verifies = verifies
    }

    /// Finds each selected copy's source, marking the solid stream files among them.
    mutating func resolveCopies(_ archive: ArchiveStorage, heldLimit: Int) {
        for index in 0...last where flags[index] & Self.selected != 0 && archive.catalog.kind(index) == .fileCopy {
            guard let source = archive.copySource(of: index) else { continue }
            guard archive.catalog.kind(source) == .file else {
                copies[index] = Self.notAFile
                continue
            }
            copies[index] = source
            // Kept only where it can be (a known size within the limit): else its copies decode it beside the pass.
            if archive.isInStream(source), let size = archive.catalog.size(source), size <= UInt64(max(heldLimit, 0)) {
                flags[source] |= Self.copied
                copyCounts[source, default: 0] += 1
            }
        }
    }

    /// Marks the stream files each selected file or copied source needs: backwards, the stream of the last one seen
    /// (streams are runs of the compressed files: they don't interleave).
    mutating func markStreams(_ archive: ArchiveStorage) {
        var neededStream = -1
        for index in stride(from: last, through: 0, by: -1) where archive.isInStream(index) {
            let stream = archive.streamStart(of: index)
            if stream == neededStream { flags[index] |= Self.needed | Self.continues }
            if flags[index] & (Self.selected | Self.copied) != 0 {
                flags[index] |= Self.needed
                neededStream = stream
            }
        }
    }

    /// The first selected entry after `index` (for naming a stream's failure), or `index`.
    func nextSelected(after index: Int) -> Int {
        var next = index + 1
        while next <= last, flags[next] & Self.selected == 0 {
            next += 1
        }
        return next <= last ? next : index
    }
}

/// A copied source's data, decoded whole in the pass and kept for its copies.
struct HeldSource {
    /// Its data, then the decoder's overrun.
    var bytes: [UInt8]
    /// Its data's count (the rest is overrun).
    let dataCount: Int
    /// Whether its checksum matched (`nil`: none, or not verifying), and the mismatch.
    let matched: Bool?
    let mismatch: RarError?
    var copiesLeft: Int
}

/// The contents read's state between entries: the pass's reader, the side reader for copies' sources not kept, what's
/// kept.
struct ContentState: ~Copyable {
    var reader: DataReader
    /// Copies' sources decoded beside the pass (made on the first such copy).
    var side: DataReader?
    /// The last entry the side reader decoded to its end, or -1.
    var sideAt = -1
    /// The entry of the solid stream whose rest is decoded (and dropped) before the stream's next file: one the
    /// consumer skipped or whose range ended, with a selected file after it in its stream.
    var pending = -1
    var held: [Int: HeldSource] = [:]
    var heldBytes = 0
    let buffer = RawStorage(byteCount: ArchiveStorage.contentChunk)
}

extension ArchiveStorage {
    /// The bytes decoded (or read) at a time, and the largest piece given.
    static let contentChunk = 1 << 20
    /// The most bytes of copies' sources a contents read keeps at once.
    package static let heldLimit = 64 << 20

    /// How an entry's bytes went: its check and whether decoding stopped before its end, or `nil` if a body stopped the
    /// read.
    typealias Given = (check: ContentCheck<RarError>, unfinished: Bool)?

    func readContents(
        _ plan: ContentPlan, from first: Int, maximumDictionarySize: UInt64, probe: ExtractionProbe?, heldLimit: Int,
        begin: (Int) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, ContentCheck<RarError>) -> ContentFlow
    ) throws(RarError) -> Bool {
        var state = ContentState(reader: DataReader(archive: self, maximumDictionarySize: maximumDictionarySize, probe: probe))
        for index in first...plan.last {
            let flags = plan.flags[index]
            guard flags != 0 else { continue }
            if Task.isCancelled { throw .cancelled }
            if flags & ContentPlan.copied != 0, let size = catalog.size(index).map({ Int(clamping: $0) }),
               size <= heldLimit - state.heldBytes {
                // A copied source: decoded whole and kept, then given from what's kept if it's selected.
                try hold(index, plan: plan, state: &state)
                guard flags & ContentPlan.selected != 0 else { continue }
                if Self.giveHeld(index, as: index, state: &state, plan: plan, begin: begin, piece: piece, end: end) {
                    return true
                }
                continue
            }
            if flags & ContentPlan.selected == 0 {
                // A file of a solid stream before a selected one: decoded and dropped.
                do throws(RarError) {
                    try finish(&state)
                    try discard(index, reader: &state.reader, buffer: state.buffer)
                } catch {
                    throw named(error, after: index, plan)
                }
                continue
            }
            let stopped: Bool
            switch catalog.kind(index) {
            case .file:
                if catalog.data(index).isStored || isInStream(index) {
                    do throws(RarError) {
                        try finish(&state)
                    } catch {
                        throw blamingPassword(error.named(catalog.path(index)), index: index)
                    }
                    if let error = ownFailure(index, named: false) { throw error.named(catalog.path(index)) }
                    let continuing = isInStream(index) && streamStart(of: index) != index
                    let result = try give(index, as: index, reader: &state.reader, continuing: continuing, buffer: state.buffer, plan: plan, begin: begin, piece: piece, end: end)
                    guard let result else { return true }
                    stopped = result.flow == .stop
                    if result.unfinished, flags & ContentPlan.continues != 0 { state.pending = index }
                } else {
                    // A compressed file outside the streams (an unknown redirection's data): decoded beside the pass.
                    stopped = try giveBeside(index, as: index, state: &state, maximumDictionarySize: maximumDictionarySize, probe: probe, plan: plan, begin: begin, piece: piece, end: end)
                }
            case .fileCopy:
                stopped = try giveCopy(index, state: &state, maximumDictionarySize: maximumDictionarySize, probe: probe, plan: plan, begin: begin, piece: piece, end: end)
            case .directory, .symbolicLink, .hardLink:
                stopped = ContentFlow.giveEntryWithoutBytes(begin: { begin(index) }, check: { .noContents }, end: { end(index, $0) })
            }
            if stopped { return true }
        }
        return false
    }

    /// `error`, from decoding stream file `index` for the entries after it, named for the next selected entry (as
    /// ``readEntry(_:limit:maximumDictionarySize:)`` names it).
    private func named(_ error: RarError, after index: Int, _ plan: ContentPlan) -> RarError {
        let next = plan.nextSelected(after: index)
        return blamingPassword(error.named(catalog.path(next)), index: next)
    }

    /// A selected file copy: its source's data, from what's kept, read from the volumes, or decoded beside the pass.
    ///
    /// - Returns: Whether a body stopped the read.
    private func giveCopy(
        _ index: Int, state: inout ContentState, maximumDictionarySize: UInt64, probe: ExtractionProbe?, plan: ContentPlan,
        begin: (Int) -> ContentFlow, piece: (RawSpan) -> ContentFlow, end: (Int, ContentCheck<RarError>) -> ContentFlow
    ) throws(RarError) -> Bool {
        guard let source = plan.copies[index] else {
            throw .missingLinkSource(catalog.path(index), catalog.linkTarget(index) ?? "")
        }
        guard source != ContentPlan.notAFile else {
            return ContentFlow.giveEntryWithoutBytes(begin: { begin(index) }, check: { .noContents }, end: { end(index, $0) })
        }
        if state.held[source] != nil {
            return Self.giveHeld(source, as: index, state: &state, plan: plan, begin: begin, piece: piece, end: end)
        }
        if !isInStream(source), catalog.data(source).isStored {
            // A stored source: read again by the pass's reader (its decoder untouched).
            do throws(RarError) {
                try finish(&state)
            } catch {
                throw blamingPassword(error.named(catalog.path(index)), index: index)
            }
            if let error = ownFailure(source, named: false) { throw error.named(catalog.path(source)) }
            let result = try give(source, as: index, reader: &state.reader, continuing: false, buffer: state.buffer, plan: plan, begin: begin, piece: piece, end: end)
            return result.map { $0.flow == .stop } ?? true
        }
        return try giveBeside(source, as: index, state: &state, maximumDictionarySize: maximumDictionarySize, probe: probe, plan: plan, begin: begin, piece: piece, end: end)
    }

    /// Entry `source`'s data, given as entry `entry`'s, decoded by the side reader: its stream from its start, or on
    /// from the side reader's last entry when that's earlier in the same stream.
    ///
    /// - Returns: Whether a body stopped the read.
    private func giveBeside(
        _ source: Int, as entry: Int, state: inout ContentState, maximumDictionarySize: UInt64, probe: ExtractionProbe?, plan: ContentPlan,
        begin: (Int) -> ContentFlow, piece: (RawSpan) -> ContentFlow, end: (Int, ContentCheck<RarError>) -> ContentFlow
    ) throws(RarError) -> Bool {
        let path = catalog.path(source)
        if state.side == nil { state.side = DataReader(archive: self, maximumDictionarySize: maximumDictionarySize, probe: probe) }
        let inStream = isInStream(source)
        let stream = streamStart(of: source)
        if inStream, stream != source {
            let sideAt = state.sideAt
            let from = sideAt >= 0 && sideAt < source && isInStream(sideAt) && streamStart(of: sideAt) == stream ? sideAt + 1 : stream
            for earlier in from..<source where isInStream(earlier) && streamStart(of: earlier) == stream {
                state.sideAt = -1
                do throws(RarError) {
                    try discard(earlier, reader: &state.side!, buffer: state.buffer)
                } catch {
                    throw blamingPassword(error.named(path), index: source)
                }
                state.sideAt = earlier
            }
        }
        state.sideAt = -1
        if let error = ownFailure(source, named: false) { throw error.named(path) }
        let continuing = inStream && stream != source
        guard let result = try give(source, as: entry, reader: &state.side!, continuing: continuing, buffer: state.buffer, plan: plan, begin: begin, piece: piece, end: end) else {
            return true
        }
        if inStream, !result.unfinished { state.sideAt = source }
        return result.flow == .stop
    }

    /// Decodes copied source `index` whole and keeps it, with its check, for its copies (and itself, if selected).
    private func hold(_ index: Int, plan: ContentPlan, state: inout ContentState) throws(RarError) {
        let selected = plan.flags[index] & ContentPlan.selected != 0
        let path = catalog.path(index)
        do throws(RarError) {
            try finish(&state)
            if let error = ownFailure(index, named: true) { throw error }
            try state.reader.start(index, continuing: streamStart(of: index) != index)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(catalog.size(index).map { Int(clamping: $0) } ?? 0)
            var checksum = plan.verifies ? checksum(index) : .none
            defer { checksum.wipe() }
            var more = true
            while more {
                if Task.isCancelled { throw .cancelled }
                let count = try Self.fill(state.buffer, from: &state.reader, more: &more)
                guard count > 0 else { break }
                let chunk = state.buffer.bytes(0..<count)
                checksum.update(chunk)
                bytes.append(copying: chunk)
            }
            var matched: Bool?, mismatch: RarError?
            if checksum.isChecked {
                do throws(RarError) {
                    try checksum.check(overrun: state.reader.overrun)
                    matched = true
                    checked(index)
                } catch {
                    matched = false
                    mismatch = blamingPassword(error.named(path), index: index)
                }
            }
            let dataCount = bytes.count
            bytes.append(contentsOf: state.reader.overrun.bytes)
            state.heldBytes += bytes.count
            let copies = plan.copyCounts[index] ?? 0
            state.held[index] = HeldSource(bytes: bytes, dataCount: dataCount, matched: matched, mismatch: mismatch, copiesLeft: copies + (selected ? 1 : 0))
        } catch {
            if error.isCancellation { throw error }
            // Its own failure where it's selected; else the stream's, for the selected entries after it.
            if selected { throw blamingPassword(error.named(path), index: index) }
            throw named(failure(after: index, error), after: index, plan)
        }
    }

    /// Gives kept source `source`'s data as entry `entry`'s, then lets it go after its last use.
    ///
    /// - Returns: Whether a body stopped the read.
    private static func giveHeld(
        _ source: Int, as entry: Int, state: inout ContentState, plan: ContentPlan,
        begin: (Int) -> ContentFlow, piece: (RawSpan) -> ContentFlow, end: (Int, ContentCheck<RarError>) -> ContentFlow
    ) -> Bool {
        guard var taken = state.held.removeValue(forKey: source) else { return false }
        taken.copiesLeft -= 1
        let held = taken
        defer {
            if held.copiesLeft > 0 { state.held[source] = held } else { state.heldBytes -= held.bytes.count }
        }
        switch begin(entry) {
        case .stop: return true
        case .skipEntry: return end(entry, .skipped) == .stop
        case .continue: break
        }
        var window = ContentWindow(range: plan.range, size: held.dataCount)
        var outcome = ContentWindow.Outcome.continue
        let all = held.bytes.span.bytes
        var start = 0
        while start < held.dataCount, outcome == .continue {
            let upper = min(start + contentChunk, held.dataCount)
            outcome = window.give(all.extracting(start..<upper), to: piece)
            start = upper
        }
        let wholeCheck = { () -> ContentCheck<RarError> in
            .wholeEntry(verifies: plan.verifies, matched: held.matched) { held.mismatch! }
        }
        guard var check = ContentCheck.ending(outcome, whole: wholeCheck) else { return true }
        if outcome == .continue, plan.range == nil, held.matched != false, held.bytes.count > held.dataCount {
            switch piece(all.extracting(held.dataCount..<held.bytes.count)) {
            case .continue: break
            case .skipEntry: check = .skipped
            case .stop: return true
            }
        }
        return end(entry, check) == .stop
    }

    /// Decodes stream file `index` and drops it (a solid stream's file before a selected one), its failures as the
    /// stream's (``failure(after:_:)``).
    private func discard(_ index: Int, reader: inout DataReader, buffer: RawStorage) throws(RarError) {
        do throws(RarError) {
            if let error = ownFailure(index, named: true) { throw error }
            try reader.start(index, continuing: streamStart(of: index) != index)
            try drop(reader: &reader, buffer: buffer)
        } catch {
            throw error.isCancellation ? error : failure(after: index, error)
        }
    }

    /// Decodes and drops the rest of the pending entry's data, if there's one.
    private func finish(_ state: inout ContentState) throws(RarError) {
        guard state.pending >= 0 else { return }
        let index = state.pending
        state.pending = -1
        do throws(RarError) {
            try drop(reader: &state.reader, buffer: state.buffer)
        } catch {
            throw error.isCancellation ? error : failure(after: index, error)
        }
    }

    /// Decodes the reader's entry to its end into `buffer`, dropping it.
    private func drop(reader: inout DataReader, buffer: RawStorage) throws(RarError) {
        var more = true
        while more {
            if Task.isCancelled { throw .cancelled }
            _ = try Self.fill(buffer, from: &reader, more: &more)
        }
    }

    /// Fills `buffer` from `reader`: the bytes read (`more`: whether there are more).
    private static func fill(_ buffer: RawStorage, from reader: inout DataReader, more: inout Bool) throws(RarError) -> Int {
        // Unsafe: an output span over the read's own buffer. Safe: only this read uses it, and its bytes are used (as
        // spans that end before the next fill) or dropped before it's filled again.
        try unsafe buffer.withOutputRawSpan(overwriting: 0..<buffer.byteCount) { space throws(RarError) -> Int in
            while space.freeCapacity > 0 {
                more = try reader.read(into: &space)
                if !more { break }
            }
            return space.byteCount
        }
    }

    /// Gives entry `source`'s data as entry `entry`'s, `reader` started on it: its start, its bytes, its end.
    ///
    /// - Returns: The end's answer and whether decoding stopped before the entry's end, or `nil` if a body stopped the
    ///   read.
    private func give(
        _ source: Int, as entry: Int, reader: inout DataReader, continuing: Bool, buffer: RawStorage, plan: ContentPlan,
        begin: (Int) -> ContentFlow, piece: (RawSpan) -> ContentFlow, end: (Int, ContentCheck<RarError>) -> ContentFlow
    ) throws(RarError) -> (flow: ContentFlow, unfinished: Bool)? {
        let path = catalog.path(source)
        do throws(RarError) {
            try reader.start(source, continuing: continuing)
        } catch {
            throw blamingPassword(error.named(path), index: source)
        }
        switch begin(entry) {
        case .stop: return nil
        case .skipEntry: return (end(entry, .skipped), true)
        case .continue: break
        }
        let given: Given
        do throws(RarError) {
            given = try giveRead(source, reader: &reader, buffer: buffer, plan: plan, path: path, piece: piece)
        } catch {
            throw error.isCancellation ? error : blamingPassword(error.named(path), index: source)
        }
        guard let given else { return nil }
        if case .checked = given.check { checked(source) }
        return (end(entry, given.check), given.unfinished)
    }

    /// Gives the started entry's bytes within the plan's range: a stored, unencrypted one from the range's start (its
    /// check then can't run), any other decoded from its start.
    private func giveRead(
        _ source: Int, reader: inout DataReader, buffer: RawStorage, plan: ContentPlan, path: String, piece: (RawSpan) -> ContentFlow
    ) throws(RarError) -> Given {
        let size = catalog.size(source).map { Int(clamping: $0) }
        var window = ContentWindow(range: plan.range, size: size)
        if !window.wantsBytes, size != 0 { return (.partialRange, true) }
        let offset = window.firstWantedOffset
        let sought = offset > 0 && reader.canSeek
        if sought {
            reader.skip(offset)
            window.skip(to: offset)
        }
        var checksum = plan.verifies && !sought ? checksum(source) : .none
        defer { checksum.wipe() }
        var more = true
        var outcome = ContentWindow.Outcome.continue
        while more, outcome == .continue {
            if Task.isCancelled { throw .cancelled }
            let count = try Self.fill(buffer, from: &reader, more: &more)
            guard count > 0 else { break }
            let bytes = buffer.bytes(0..<count)
            checksum.update(bytes)
            outcome = window.give(bytes, to: piece)
        }
        if sought, outcome == .continue { return (.partialRange, false) }
        var matched: Bool?, mismatch: RarError?
        if outcome == .continue, checksum.isChecked {
            do throws(RarError) {
                try checksum.check(overrun: reader.overrun)
                matched = true
            } catch {
                matched = false
                mismatch = error
            }
        }
        let whole = { () -> ContentCheck<RarError> in
            .wholeEntry(verifies: plan.verifies, matched: matched) { self.blamingPassword(mismatch!.named(path), index: source) }
        }
        guard var check = ContentCheck.ending(outcome, whole: whole) else { return nil }
        // What the decoder produced past the size, which the checksum covers: given after the size's bytes in a whole
        // read, once it matched.
        if outcome == .continue, plan.range == nil, matched != false, reader.overrun.count > 0 {
            switch piece(reader.overrun.bytes.span.bytes) {
            case .continue: break
            case .skipEntry: check = .skipped
            case .stop: return nil
            }
        }
        return (check, outcome != .continue)
    }
}
