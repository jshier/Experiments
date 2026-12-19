public import Bytes

// Reading entries' contents into a consumer's bodies (Bytes' `ContentFlow`, `ContentCheck`, `ContentWindow`): the
// primitive NativeArchives' `SevenZipReading` adapts to its sinks. One pass per folder: the selected entries sorted by
// where their data is, each folder decoded once from its start up to its last selected entry, the bytes between them
// decoded into one scratch buffer and dropped.

extension SevenZipArchive {
    /// Reads the entries at `indices` into the three bodies, each within `range`.
    ///
    /// Entries come in the order their data is decoded, whatever the order of `indices` (duplicates are read once):
    /// those without data (directories, empty files, anti-items) first, in archive order; then each folder's selected
    /// entries in the folder's order. Each folder is decoded once, from its start (7z can't start a folder elsewhere)
    /// up to its last selected entry, the entries between them decoded and dropped. A symbolic link's contents are its
    /// target's bytes, as ``linkTarget(of:)`` reads them.
    ///
    /// For each entry: `begin` with its index (its position in ``entries``), then `piece` with its bytes within `range`
    /// (a decoded buffer at a time: up to 1 MiB, valid only during the call), then `end` with its check:
    /// - `.checked` or `.failed(…)` (``SevenZipError/crcMismatch(_:expected:actual:)``, or
    ///   ``SevenZipError/incorrectPassword(_:)`` in an encrypted folder while ``isPasswordVerified`` is `false`) once
    ///   decoded to its end with a CRC; `.noChecksum` without one; `.disabled` when `verifies` is `false`;
    /// - `.partialRange` when `range` ended before the entry did and the buffer holding its end didn't reach the entry's
    ///   (decoding stops there, or the rest is dropped if a later selected entry needs it); a range whose last buffer
    ///   reaches the entry's end (a small entry's, always) is checked;
    /// - `.skipped` when `begin` or `piece` answered `.skipEntry` (no more pieces for it);
    /// - `.noContents` for a directory or an anti-item; an empty file's is `.checked` (or `.failed`) against its CRC if
    ///   it has one, else `.noChecksum`.
    ///
    /// A `.stop` from any body ends the read at once. A matching CRC in an encrypted folder proves the password
    /// (``isPasswordVerified`` becomes `true`), as ``checkPassword()`` does.
    ///
    /// - Parameters:
    ///   - indices: Positions in ``entries``, in any order.
    ///   - range: The bytes of each entry to give (`nil`: all), clamped to the entry.
    ///   - verifies: Whether to check each entry decoded to its end against its CRC.
    ///   - begin: Called with an entry's index before its pieces: `.skipEntry` gives none of them.
    ///   - piece: Called with the entry's next bytes within `range`.
    ///   - end: Called with an entry's index and its check after its pieces.
    /// - Returns: `true` if a body answered `.stop`.
    /// - Throws: ``SevenZipError/cancelled`` when the task is cancelled (checked between entries and every MiB
    ///   decoded); for an entry's folder, before anything of the entry is given: ``SevenZipError/passwordRequired(_:)``,
    ///   ``SevenZipError/unsupportedMethod(_:_:)``, ``SevenZipError/unsupportedFeature(_:)``, and failures to decode
    ///   the bytes before it; while it's given: ``SevenZipError/decoding(_:_:)`` (or
    ///   ``SevenZipError/incorrectPassword(_:)`` in an encrypted folder whose password isn't verified), named after the
    ///   entry; ``SevenZipError/invalidHeader(_:)`` for entries whose data overlaps.
    /// - Precondition: Every index is a position in ``entries``.
    public func readContents(
        at indices: some Collection<Int>, range: Range<Int>? = nil, verifies: Bool = true,
        begin: (Int) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, ContentCheck<SevenZipError>) -> ContentFlow
    ) throws(SevenZipError) -> Bool {
        try readContents(at: indices, range: range, verifies: verifies, folderStarted: { _ in }, begin: begin, piece: piece, end: end)
    }

    /// ``readContents(at:range:verifies:begin:piece:end:)``, calling `folderStarted` with each folder's index as its
    /// decoding starts: for tests that a folder is decoded once.
    package func readContents(
        at indices: some Collection<Int>, range: Range<Int>?, verifies: Bool,
        folderStarted: (Int) -> Void,
        begin: (Int) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, ContentCheck<SevenZipError>) -> ContentFlow
    ) throws(SevenZipError) -> Bool {
        let entries = storage.entries
        var selected = Array(indices)
        for index in selected {
            precondition(entries.indices.contains(index), "an index of the archive's entries")
        }
        // Entries without data (folder -1) first, in archive order; then by folder and offset in it.
        selected.sort { first, second in
            let one = entries[first], other = entries[second]
            if one.folder != other.folder { return one.folder < other.folder }
            if one.folderOffset != other.folderOffset { return one.folderOffset < other.folderOffset }
            return first < second
        }
        var reader = ContentReader(storage: storage, range: range, verifies: verifies)
        var cursor = 0
        while cursor < selected.count {
            let index = selected[cursor]
            let folder = entries[index].folder
            var last = cursor + 1
            while last < selected.count, entries[selected[last]].folder == folder {
                last += 1
            }
            if folder < 0 {
                for (position, index) in selected[cursor..<last].enumerated() where position == 0 || selected[cursor + position - 1] != index {
                    if Task.isCancelled { throw .cancelled }
                    if reader.giveEmpty(entries[index], begin: begin, end: end) { return true }
                }
            } else if try reader.read(folder: folder, selected[cursor..<last], folderStarted: folderStarted, begin: begin, piece: piece, end: end) {
                return true
            }
            cursor = last
        }
        return false
    }
}

/// One read's decoder (its coder objects made at the first folder and reused by the next ones of the same shape) and
/// buffer.
private struct ContentReader {
    let storage: ArchiveStorage
    let range: Range<Int>?
    let verifies: Bool
    let decoder: FolderDecoder
    /// The decoded bytes, a buffer at a time: given to `piece`, or dropped. Made at the first folder.
    var buffer: RawStorage?

    /// A buffer of 1 MiB: pieces as large as that, and a cancellation check each.
    static let bufferSize = 1 << 20

    init(storage: ArchiveStorage, range: Range<Int>?, verifies: Bool) {
        self.storage = storage
        self.range = range
        self.verifies = verifies
        decoder = FolderDecoder(archive: storage)
    }

    /// An entry without data: its start and end.
    ///
    /// - Returns: `true` if a body answered `.stop`.
    func giveEmpty(_ entry: SevenZipEntry, begin: (Int) -> ContentFlow, end: (Int, ContentCheck<SevenZipError>) -> ContentFlow) -> Bool {
        ContentFlow.giveEntryWithoutBytes(begin: { begin(entry.index) }, check: { () -> ContentCheck<SevenZipError> in
            if entry.kind == .directory || entry.isAnti { return .noContents }
            // The CRC of no bytes is 0.
            return .wholeEntry(verifies: verifies, matched: entry.crc.map { $0 == 0 }) {
                .crcMismatch(entry.path, expected: entry.crc ?? 0, actual: 0)
            }
        }, end: { end(entry.index, $0) })
    }

    /// Folder `folder`'s selected entries (sorted by offset, perhaps repeated), decoded from the folder's start up to
    /// the last one.
    ///
    /// - Returns: `true` if a body answered `.stop`.
    mutating func read(
        folder folderIndex: Int, _ selected: ArraySlice<Int>,
        folderStarted: (Int) -> Void,
        begin: (Int) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, ContentCheck<SevenZipError>) -> ContentFlow
    ) throws(SevenZipError) -> Bool {
        let entries = storage.entries
        let database = storage.database
        let folder = database.folders[folderIndex]
        let buffer = buffer ?? RawStorage(byteCount: Self.bufferSize)
        self.buffer = buffer
        let decoder = decoder
        // A model too large to keep goes after its folder (as verification's and the writers' do).
        defer {
            if FolderDecoder.memory(of: folder, in: database).model > FolderDecoder.keptMemory { decoder.releaseMemory() }
        }
        // The entry being read, or the next one (bytes dropped before it): what errors are named after.
        var name = entries[selected[selected.startIndex]].path
        do throws(SevenZipError) {
            let stream = try decoder.start(folderIndex)
            folderStarted(folderIndex)
            // Where decoding is in the folder's output.
            var position = 0
            var previous = -1
            for index in selected where index != previous {
                previous = index
                let entry = entries[index]
                name = entry.path
                if Task.isCancelled { throw .cancelled }
                // Substreams are back to back: one starting before where decoding is overlaps the last.
                guard entry.folderOffset >= position else { throw .invalidHeader("folder's substreams (\(entry.path) overlaps another entry)") }
                try SevenZipVerifier.skip(entry.folderOffset - position, stream: stream, buffer: buffer)
                position = entry.folderOffset
                switch begin(index) {
                case .stop: return true
                case .skipEntry:
                    if end(index, .skipped) == .stop { return true }
                    continue
                case .continue: break
                }
                let size = Int(clamping: entry.size)
                var window = ContentWindow(range: range, size: size)
                let check: ContentCheck<SevenZipError>
                if size > 0, !window.wantsBytes {
                    // Nothing of it is wanted: not decoded (unless a later selected entry needs its bytes).
                    check = .partialRange
                } else {
                    let checksums = verifies && entry.crc != nil
                    var crc: UInt32 = 0
                    var remaining = size
                    var outcome = ContentWindow.Outcome.continue
                    while remaining > 0 {
                        if Task.isCancelled { throw .cancelled }
                        let count = min(remaining, buffer.byteCount)
                        // Unsafe: the buffer's bytes, to decode into. Safe: `count` is within it, and this read owns it.
                        let read = try unsafe buffer.withOutputRawSpan(overwriting: 0..<count) { output throws(SevenZipError) -> Int in
                            while output.freeCapacity > 0, try stream.read(into: &output) {}
                            return output.byteCount
                        }
                        guard read == count else { throw .decoding(.insufficientData, "") }
                        remaining -= count
                        position += count
                        let chunk = buffer.bytes(0..<count)
                        if checksums { crc = CRC32.checksum(chunk, continuing: crc) }
                        outcome = window.give(chunk, to: piece)
                        if outcome != .continue { break }
                    }
                    let ending = ContentCheck<SevenZipError>.ending(outcome) {
                        let matched = entry.crc.map { $0 == crc }
                        // A matching CRC proves the password (as `checkPassword()`'s does).
                        if verifies, matched == true, folder.isEncrypted, size > 0 { storage.verifyPassword() }
                        return .wholeEntry(verifies: verifies, matched: matched) {
                            SevenZipError.crcMismatch("", expected: entry.crc ?? 0, actual: crc)
                                .named(entry.path, encrypted: storage.blamesPassword(folder.isEncrypted))
                        }
                    }
                    guard let ending else { return true }
                    check = ending
                }
                if end(index, check) == .stop { return true }
            }
            return false
        } catch {
            if error == .cancelled { throw error }
            throw error.named(name, encrypted: storage.blamesPassword(folder.isEncrypted))
        }
    }
}
