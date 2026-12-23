public import Bytes
import BytesCompression
import Disk

public extension TNEFArchive {
    /// Reads files' contents without writing them, in the archive's order.
    ///
    /// For each selected entry: `begin` (which may skip it, or stop), then `piece` with its bytes in order, then `end` with what
    /// was checked. Folders have a start and an end, and no contents.
    ///
    /// - Parameters:
    ///   - entries: The entries' indices; repeats are read once.
    ///   - range: The bytes wanted of each, or `nil` for all. A file cut short of its end isn't checked.
    ///   - verifies: Whether to check sums.
    ///   - begin: Called before an entry's bytes.
    ///   - piece: Called with them, valid during the call.
    ///   - end: Called after them.
    /// - Returns: Whether a body answered `.stop`.
    /// - Throws: The first error, naming the entry.
    /// - Precondition: Indices of the archive's entries.
    func readContents(
        of entries: some Collection<Int>, range: Range<Int>? = nil, verifies: Bool = true,
        begin: (Int) -> ContentFlow, piece: (RawSpan) -> ContentFlow, end: (Int, ContentCheck<TNEFError>) -> ContentFlow
    ) throws(TNEFError) -> Bool {
        var selected = [Int](entries)
        precondition(selected.allSatisfy { records.indices.contains($0) }, "an index of the archive's entries")
        selected.sort()
        let pump = PayloadPump()
        var previous = -1
        for index in selected where index != previous {
            previous = index
            if Task.isCancelled { throw .cancelled }
            do throws(TNEFError) {
                if try read(index, range: range, verifies: verifies, pump: pump, begin: begin, piece: piece, end: end) { return true }
            } catch {
                throw error.named(path(of: index))
            }
        }
        return false
    }

    private func read(
        _ index: Int, range: Range<Int>?, verifies: Bool, pump: PayloadPump,
        begin: (Int) -> ContentFlow, piece: (RawSpan) -> ContentFlow, end: (Int, ContentCheck<TNEFError>) -> ContentFlow
    ) throws(TNEFError) -> Bool {
        typealias Check = ContentCheck<TNEFError>
        let record = records[index]
        guard record.kind == .file else {
            return ContentFlow.giveEntryWithoutBytes(begin: { begin(index) }, check: { Check.noContents }, end: { end(index, $0) })
        }
        if record.isTruncated { throw .truncated("") }
        if let lack = record.lack { throw lack.error }
        switch begin(index) {
        case .stop: return true
        case .skipEntry: return end(index, .skipped) == .stop
        case .continue: break
        }
        var window = ContentWindow(range: range, size: record.payload.count)
        guard window.wantsBytes else { return end(index, .partialRange) == .stop }
        var sum = AttributeSum()
        let outcome = try rethrowing(as: { TNEFError($0) }) { () throws(PayloadError) in
            try pump.give(
                record.payloadToRead, of: file, part: 0..<record.payload.count, into: &window, checksum: &sum, updates: verifies, piece
            )
        }
        switch outcome {
        case .stop: return true
        case .skipEntry: return end(index, .skipped) == .stop
        case .rangeEnd: return end(index, .partialRange) == .stop
        case .continue: break
        }
        let check: Check = if range != nil, window.given < record.payload.count {
            .partialRange
        } else if !verifies {
            .disabled
        } else if record.hasSum {
            record.sum == sum.value ? .checked : .failed(.checksumMismatch(path(of: index), expected: record.sum, actual: sum.value))
        } else {
            .noChecksum
        }
        return end(index, check) == .stop
    }

    /// A file's contents, checked, whole: for small files.
    ///
    /// - Throws: ``TNEFError/truncated(_:)``, ``TNEFError/checksumMismatch(_:expected:actual:)``.
    func contents(of entry: TNEFEntry) throws(TNEFError) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(entry.size)
        var failure: TNEFError?
        _ = try readContents(of: [entry.index], begin: { _ in .continue }, piece: { piece in
            // Unsafe: the piece's bytes, copied. Safe: read during the call.
            piece.withUnsafeBytes { unsafe bytes.append(contentsOf: $0) }
            return .continue
        }, end: { _, check in
            if case let .failed(error) = check { failure = error }
            return .continue
        })
        if let failure { throw failure }
        return bytes
    }
}
