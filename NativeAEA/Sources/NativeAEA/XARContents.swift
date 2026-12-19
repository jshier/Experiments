public import Bytes

// XAR's contents read: members are independent in the heap, so each selected one is decoded alone with its checksums
// (`XARStepper`, extraction's and verification's decoding), a stored one sliced from the mapping where a range starts
// inside it.

extension XARArchive {
    /// Reads the members at `indices` into the three bodies, each within `range`.
    ///
    /// Members come in index order (the TOC's), duplicates read once. For each: `begin` with its index, then `piece`
    /// with its bytes within `range` (up to 1 MiB, valid only during the call), then `end` with its check:
    /// - `.checked` when decoded to its end against its checksums (archived, extracted) and size, `.noChecksum` when the
    ///   TOC gives none this computes (and for a file without data), `.disabled` when `verifies` is `false` (the size
    ///   is still checked);
    /// - `.failed(…)`: ``XARError/checksumMismatch(_:_:)`` or ``XARError/sizeMismatch(_:)``, named after the member;
    /// - `.partialRange` when `range` ended before the member did (decoding stops there; a stored member's range is
    ///   sliced from its start, `firstWantedOffset`); `.skipped` after a body's `.skipEntry`;
    /// - `.noContents` for directories, symbolic links, and special files. A hard link's contents are its original's.
    ///
    /// A `.stop` from any body ends the read at once.
    ///
    /// - Returns: `true` if a body answered `.stop`.
    /// - Throws: ``XARError/invalidArchive(_:)`` before anything is read if an index isn't one of the archive's members
    ///   (`entries`' indices); ``XARError/cancelled`` (checked between members and pieces); before a member's `begin`, for a member
    ///   that fails on its own (its name, its fields, a hard link without its original) ``XARError/invalidArchive(_:)``;
    ///   ``XARError/truncated(_:)``, ``XARError/unsupportedEncoding(_:_:)``, ``XARError/decoding(_:_:)``, named after
    ///   the member.
    public func readContents(
        at indices: some Collection<Int>, range: Range<Int>? = nil, verifies: Bool = true,
        begin: (Int) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, ContentCheck<XARError>) -> ContentFlow
    ) throws(XARError) -> Bool {
        let records = catalog.records
        var selected = Array(indices)
        for index in selected {
            guard records.indices.contains(index) else { throw .invalidArchive("no member at index \(index)") }
        }
        selected.sort()
        var reader = XARMemberReader()
        var previous = -1
        for index in selected where index != previous {
            previous = index
            if Task.isCancelled { throw .cancelled }
            try rethrowing(as: { $0.named(path(of: index)) }) { () throws(XARError) in try catalog.check(index) }
            let record = records[index]
            let holder = record.kind == .hardLink && record.original >= 0 ? records[Int(record.original)] : record
            guard holder.kind == .file, let data = holder.data else {
                let check: ContentCheck<XARError> = holder.kind == .file ? .wholeEntry(verifies: verifies, matched: nil, failure: { .cancelled }) : .noContents
                if ContentFlow.giveEntryWithoutBytes(begin: { begin(index) }, check: { check }, end: { end(index, $0) }) { return true }
                continue
            }
            switch begin(index) {
            case .stop: return true
            case .skipEntry:
                if end(index, .skipped) == .stop { return true }
                continue
            case .continue: break
            }
            guard let check = try readMember(index, data, range: range, verifies: verifies, reader: &reader, piece: piece) else { return true }
            if end(index, check) == .stop { return true }
        }
        return false
    }

    /// One member's data to `piece`: its check, or `nil` if `piece` stopped the read.
    private func readMember(
        _ index: Int, _ member: XARDataRef, range: Range<Int>?, verifies: Bool, reader: inout XARMemberReader, piece: (RawSpan) -> ContentFlow
    ) throws(XARError) -> ContentCheck<XARError>? {
        var data = member
        let hasChecksum = data.archived.kind != nil || data.extracted.kind != nil
        if !verifies {
            data.archived = XARChecksumRef()
            data.extracted = XARChecksumRef()
        }
        var window = ContentWindow(range: range, size: data.size)
        if data.size > 0, !window.wantsBytes { return .partialRange }
        // A stored member whose range starts inside it: sliced from the mapping there (its checksums can't run).
        if data.encoding == .none, window.firstWantedOffset > 0 {
            let heap = file.bytes.extracting(heapStart...)
            guard XARCatalog.isWithinHeap(data, heapSize: heap.byteCount) else { throw XARError.truncated("").named(path(of: index)) }
            guard data.length == data.size else { return .failed(.sizeMismatch(path(of: index))) }
            let stored = heap.extracting(data.offset..<(data.offset + data.length))
            window.skip(to: window.firstWantedOffset)
            var offset = window.firstWantedOffset
            var outcome = ContentWindow.Outcome.continue
            while offset < stored.byteCount, outcome == .continue {
                if Task.isCancelled { throw .cancelled }
                let count = min(XARMemberReader.pieceSize, stored.byteCount - offset)
                outcome = window.give(stored.extracting(offset..<(offset + count)), to: piece)
                offset += count
            }
            // Read to its end from inside it: its checksums never saw its start.
            return ContentCheck.ending(outcome, whole: { .partialRange })
        }
        var stepper = XARStepper(data: data)
        var outcome = ContentWindow.Outcome.continue
        while outcome == .continue {
            if Task.isCancelled { throw .cancelled }
            // Unsafe: a piece in the reader's buffer or the mapping. Safe: given on before the next step reuses it.
            let step = unsafe Result { () throws(XARError) in try unsafe stepper.next(with: &reader, in: self) }
            let next: UnsafeRawBufferPointer?
            switch unsafe step {
            case let .success(bytes): unsafe next = unsafe bytes
            case let .failure(error):
                switch error {
                case .checksumMismatch, .sizeMismatch: return .failed(error.named(path(of: index)))
                default: throw error.named(path(of: index))
                }
            }
            // Unsafe: the step's piece. Safe: valid until the next step, and only read during `give`.
            guard let bytes = unsafe next else { break }
            outcome = window.give(unsafe RawSpan(_unsafeBytes: bytes), to: piece)
        }
        // Decoded to the member's end (`.continue`): its checksums ran, covering the bytes given whatever the range.
        return ContentCheck.ending(outcome, whole: { .wholeEntry(verifies: verifies, matched: hasChecksum ? true : nil, failure: { .cancelled }) })
    }

    /// A member's path, for an error: its names joined from the root (only on failure).
    private func path(of index: Int) -> String {
        let catalog = catalog
        var names: [String] = []
        var current = index
        var hops = 0
        while current >= 0, hops <= catalog.records.count {
            let record = catalog.records[current]
            names.append(String(decoding: catalog.text(record.name), as: UTF8.self))
            current = Int(record.parent)
            hops += 1
        }
        return names.reversed().joined(separator: "/")
    }
}
