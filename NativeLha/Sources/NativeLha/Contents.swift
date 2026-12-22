public import Bytes
import BytesCompression
import Disk

/// A file's part to read: an entry's index, and which fork.
public typealias LhaForkSelection = (entry: Int, fork: LhaFork)

public extension LhaArchive {
    /// Reads files' contents without writing them, in the archive's order.
    ///
    /// For each selected fork: `begin` (which may skip it, or stop), then `piece` with its bytes in order, then `end` with what
    /// was checked. Folders and links have a start and an end, and no contents. Each
    /// fork of a Mac file is a reading of all of it: its CRC covers both.
    ///
    /// - Parameters:
    ///   - forks: What to read; repeats are read once.
    ///   - range: The bytes wanted of each, or `nil` for all. A file cut short of its end isn't checked.
    ///   - verifies: Whether to check CRCs.
    ///   - begin: Called before a fork's bytes.
    ///   - piece: Called with them, valid during the call.
    ///   - end: Called after them.
    /// - Returns: Whether a body answered `.stop`.
    /// - Throws: The first error, naming the entry.
    /// - Precondition: Indices of the archive's entries.
    func readContents(
        of forks: some Collection<LhaForkSelection>, range: Range<Int>? = nil, verifies: Bool = true,
        begin: (Int, LhaFork) -> ContentFlow, piece: (RawSpan) -> ContentFlow, end: (Int, LhaFork, ContentCheck<LhaError>) -> ContentFlow
    ) throws(LhaError) -> Bool {
        var selected: [LhaForkSelection] = []
        selected.reserveCapacity(forks.count)
        for fork in forks {
            precondition(records.indices.contains(fork.entry), "an index of the archive's entries")
            selected.append(fork)
        }
        // A Mac file's data fork comes first in it.
        selected.sort { ($0.entry, $0.fork == .data ? 0 : 1) < ($1.entry, $1.fork == .data ? 0 : 1) }
        let pump = PayloadPump()
        var cursor = 0
        while cursor < selected.count {
            let item = selected[cursor]
            cursor += 1
            if cursor > 1, selected[cursor - 2] == item { continue }
            if Task.isCancelled { throw .cancelled }
            do throws(LhaError) {
                if try read(item, range: range, verifies: verifies, pump: pump, begin: begin, piece: piece, end: end) { return true }
            } catch {
                throw error.named(path(of: item.entry))
            }
        }
        return false
    }

    private func read(
        _ item: LhaForkSelection, range: Range<Int>?, verifies: Bool, pump: PayloadPump,
        begin: (Int, LhaFork) -> ContentFlow, piece: (RawSpan) -> ContentFlow, end: (Int, LhaFork, ContentCheck<LhaError>) -> ContentFlow
    ) throws(LhaError) -> Bool {
        typealias Check = ContentCheck<LhaError>
        let record = records[item.entry]
        let mac = record.mac >= 0 ? macFiles[Int(record.mac)] : nil
        let fork = item.fork == .data ? mac?.data ?? 0..<record.size : mac?.resource ?? 0..<0
        guard record.kind == .file, item.fork == .data || !fork.isEmpty else {
            return ContentFlow.giveEntryWithoutBytes(
                begin: { begin(item.entry, item.fork) }, check: { Check.noContents }, end: { end(item.entry, item.fork, $0) }
            )
        }
        // As extraction refuses it, before its start is given.
        try LhaExtractor.check(record)
        switch begin(item.entry, item.fork) {
        case .stop: return true
        case .skipEntry: return end(item.entry, item.fork, .skipped) == .stop
        case .continue: break
        }
        var window = ContentWindow(range: range, size: fork.count)
        guard window.wantsBytes else { return end(item.entry, item.fork, .partialRange) == .stop }
        try rethrowing(as: { LhaError($0) }) { () throws(PayloadError) in try pump.begin(record.payloadToRead!, of: file) }
        var crc = CRC16ARC()
        var position = 0
        var outcome = ContentWindow.Outcome.continue
        while true {
            if position > 0, Task.isCancelled { throw .cancelled }
            // Unsafe: a chunk of the pump's, or of the mapping. Safe: read before the next call into the pump.
            let chunk = try unsafe rethrowing(as: { LhaError($0) }) { () throws(PayloadError) in try unsafe pump.next() }
            let bytes = unsafe RawSpan(_unsafeBytes: chunk.bytes)
            let start = position
            position += bytes.byteCount
            guard position <= record.size else { throw .sizeMismatch("", expected: record.size, actual: position) }
            if verifies { crc.update(bytes) }
            let part = fork.clamped(to: start..<position)
            if outcome == .continue, !part.isEmpty || fork.isEmpty && start == 0 {
                outcome = window.give(bytes.extracting((part.lowerBound - start)..<(part.upperBound - start)), to: piece)
            }
            // The rest of a Mac file is still read for its CRC, which covers all of it.
            if unsafe outcome != .continue || chunk.isLast { break }
        }
        switch outcome {
        case .stop: return true
        case .skipEntry: return end(item.entry, item.fork, .skipped) == .stop
        case .rangeEnd: return end(item.entry, item.fork, .partialRange) == .stop
        case .continue: break
        }
        guard position == record.size else { throw .sizeMismatch("", expected: record.size, actual: position) }
        let check: Check = if range != nil, window.given < fork.count {
            .partialRange
        } else if !verifies {
            .disabled
        } else if let stored = record.crc {
            stored == crc.value ? .checked : .failed(.crcMismatch(path(of: item.entry), expected: stored, actual: crc.value))
        } else {
            .noChecksum
        }
        return end(item.entry, item.fork, check) == .stop
    }

    /// A file's contents, decoded and checked, whole: for small files.
    ///
    /// - Throws: ``LhaError/unsupportedMethod(_:_:)``, ``LhaError/truncated(_:)``, ``LhaError/decoding(_:_:)``,
    ///   ``LhaError/sizeMismatch(_:expected:actual:)``, ``LhaError/crcMismatch(_:expected:actual:)``.
    func contents(of entry: LhaEntry, fork: LhaFork = .data) throws(LhaError) -> [UInt8] {
        var bytes: [UInt8] = []
        // The header's size, believed up to 16 MiB: past it the array grows as the file decodes.
        bytes.reserveCapacity(min(fork == .data ? entry.size : entry.resourceForkSize, 1 << 24))
        var failure: LhaError?
        _ = try readContents(of: [(entry.index, fork)], begin: { _, _ in .continue }, piece: { piece in
            // Unsafe: the piece's bytes, copied. Safe: read during the call.
            piece.withUnsafeBytes { unsafe bytes.append(contentsOf: $0) }
            return .continue
        }, end: { _, _, check in
            if case let .failed(error) = check { failure = error }
            return .continue
        })
        if let failure { throw failure }
        return bytes
    }
}
