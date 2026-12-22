public import Bytes
import Disk

// Reading forks' contents into a consumer's bodies (Bytes' `ContentFlow`, `ContentCheck`, `ContentWindow`): the primitive
// NativeArchives' adapter for this package takes. MacBinary's and AppleSingle's forks (and a StuffIt split file's, joined)
// are slices of the mapping, given as spans of it; BinHex's and uuencode's are decoded a piece at a time, the bytes before
// a range dropped and the decoding stopped after it.

/// One of a file's two forks.
public enum MacFork: Sendable, Hashable {
    case data, resource
}

public extension MacEncodedFile {
    /// Reads the forks named into the three bodies, each within `range`.
    ///
    /// Forks come in file order (by file index, the data fork before the resource fork), whatever the order of `forks`
    /// (duplicates are read once). For each: `begin`, then `piece` with its bytes within `range` (up to 1 MiB at a time:
    /// spans of the mapping for MacBinary, AppleSingle, and AppleDouble, a decoded buffer's for the text formats; valid
    /// only during the call), then `end` with its check:
    /// - `.checked` or `.failed(…)` (``MacEncodingError/checksumMismatch(_:expected:actual:)``) for a BinHex fork decoded
    ///   to its end: its CRC-16 (the header's was checked when the file was opened);
    /// - `.noChecksum` for the others decoded to their end (MacBinary's CRC covers its header, not a fork; uuencode and
    ///   Base64 have none, their damaged lines throw);
    /// - `.disabled` when `verifies` is `false`, in place of those;
    /// - `.partialRange` when `range` ended before the fork did, or none of it was wanted;
    /// - `.skipped` when `begin` or `piece` answered `.skipEntry` (no more pieces for it);
    /// - `.noContents` for a fork the file doesn't have (AppleDouble's data fork, uuencode's resource fork).
    ///
    /// A BinHex file's resource fork follows its data fork in the text: reading it decodes the data fork too, dropped
    /// (and its CRC isn't reported when only the resource fork is named: that failure is the data fork's). An empty
    /// fork is given as `begin` then `end`. A `.stop` from any body ends the read at once.
    ///
    /// - Parameters:
    ///   - forks: Forks to read: indices into ``files``, in any order.
    ///   - range: The bytes of each fork to give (`nil`: all), clamped to the fork.
    ///   - verifies: Whether to check a fork decoded to its end against its CRC.
    ///   - begin: Called with a fork's file index and fork before its pieces: `.skipEntry` gives none of them.
    ///   - piece: Called with the fork's next bytes within `range`.
    ///   - end: Called with a fork's file index and fork, and its check, after its pieces.
    /// - Returns: `true` if a body answered `.stop`.
    /// - Throws: ``MacEncodingError/cancelled`` when the task is cancelled (checked between forks and every MiB decoded);
    ///   ``MacEncodingError/closed``; ``MacEncodingError/truncated(_:)`` and ``MacEncodingError/invalid(_:)`` for damaged
    ///   text or a fork outside the file.
    func readContents(
        of forks: some Collection<(file: Int, fork: MacFork)>, range: Range<Int>?, verifies: Bool,
        begin: (Int, MacFork) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, MacFork, ContentCheck<MacEncodingError>) -> ContentFlow
    ) throws(MacEncodingError) -> Bool {
        let mapped = try mapped()
        var keys: [Int] = []
        keys.reserveCapacity(forks.count)
        for (file, fork) in forks {
            precondition(files.indices.contains(file), "an index of the file's files")
            keys.append(file << 1 | (fork == .resource ? 1 : 0))
        }
        keys.sort()
        var previous = -1
        keys.removeAll { key in
            defer { previous = key }
            return key == previous
        }
        guard !keys.isEmpty else { return false }
        let selected = keys.map { (file: $0 >> 1, fork: $0 & 1 == 0 ? MacFork.data : .resource) }
        switch layout {
        case let .macBinary(header):
            return try Self.readSlices(
                selected, ranges: (header.data, header.resource), in: mapped, range: range, verifies: verifies, begin: begin, piece: piece, end: end
            )
        case let .appleSingle(header):
            return try Self.readSlices(
                selected, ranges: (header.data, header.resource), in: mapped, range: range, verifies: verifies, begin: begin, piece: piece, end: end
            )
        case let .binHex(textStart, header):
            return try Self.readBinHex(
                selected, header: header, textStart: textStart, in: mapped, range: range, verifies: verifies, begin: begin, piece: piece, end: end
            )
        case let .uuencode(sections):
            return try Self.readUUEncoded(
                selected, sections: sections, in: mapped, range: range, verifies: verifies, begin: begin, piece: piece, end: end
            )
        }
    }

    /// A piece's most bytes, and the decoding scratch's size.
    private static var pieceSize: Int { 1 << 20 }

    /// `begin`, `body`, `end` for one fork.
    ///
    /// - Parameter body: Gives the fork's pieces; the check, or `nil` if a body answered `.stop`.
    /// - Returns: `true` if a body answered `.stop`.
    private static func deliver(
        _ file: Int, _ fork: MacFork,
        begin: (Int, MacFork) -> ContentFlow,
        end: (Int, MacFork, ContentCheck<MacEncodingError>) -> ContentFlow,
        body: () throws(MacEncodingError) -> ContentCheck<MacEncodingError>?
    ) throws(MacEncodingError) -> Bool {
        try checkCancellation()
        switch begin(file, fork) {
        case .stop: return true
        case .skipEntry: return end(file, fork, .skipped) == .stop
        case .continue: break
        }
        guard let check = try body() else { return true }
        return end(file, fork, check) == .stop
    }

    /// The check at the end of a fork given in full or cut short.
    private static func check(
        after outcome: ContentWindow.Outcome, verifies: Bool, decoded: () throws(MacEncodingError) -> ContentCheck<MacEncodingError>
    ) throws(MacEncodingError) -> ContentCheck<MacEncodingError>? {
        switch outcome {
        case .stop: nil
        case .skipEntry: .skipped
        case .rangeEnd: .partialRange
        case .continue: try decoded()
        }
    }

    // MARK: Slices of the mapping

    /// MacBinary's, AppleSingle's, and AppleDouble's forks: spans of the mapping, sought to the range's start.
    private static func readSlices(
        _ selected: [(file: Int, fork: MacFork)], ranges: (data: Range<Int>?, resource: Range<Int>?), in mapped: MappedFile,
        range: Range<Int>?, verifies: Bool,
        begin: (Int, MacFork) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, MacFork, ContentCheck<MacEncodingError>) -> ContentFlow
    ) throws(MacEncodingError) -> Bool {
        let bytes = mapped.bytes
        for (file, fork) in selected {
            let stop = try deliver(file, fork, begin: begin, end: end) { () throws(MacEncodingError) -> ContentCheck<MacEncodingError>? in
                guard let fork = fork == .data ? ranges.data : ranges.resource else { return .noContents }
                guard fork.upperBound <= bytes.byteCount else { throw .truncated(fork == ranges.data ? "data fork" : "resource fork") }
                var window = ContentWindow(range: range, size: fork.count)
                if fork.count > 0, !window.wantsBytes { return .partialRange }
                var outcome = ContentWindow.Outcome.continue
                if window.wantsBytes {
                    var position = window.firstWantedOffset
                    window.skip(to: position)
                    let limit = min(fork.count, window.range.upperBound)
                    var readAhead = MappedFile.ReadAhead()
                    while position < limit {
                        try checkCancellation()
                        readAhead.advance(mapped, from: fork.lowerBound + position, to: fork.lowerBound + limit)
                        let count = min(pieceSize, limit - position)
                        let start = fork.lowerBound + position
                        outcome = window.give(bytes.extracting(start..<(start + count)), to: piece)
                        position += count
                        if outcome != .continue { break }
                    }
                }
                return try check(after: outcome, verifies: verifies) { verifies ? .noChecksum : .disabled }
            }
            if stop { return true }
        }
        return false
    }

    // MARK: Decoded

    /// Decodes one fork through `fill` into `scratch` a piece at a time, giving the range's part to `piece`.
    ///
    /// - Parameter fill: Decodes into the span; the bytes decoded, or `nil` once the fork ends.
    /// - Returns: What the window says at the end: `.continue` when the fork was decoded to its end.
    private static func pump(
        scratch: UnsafeMutableRawBufferPointer, window: inout ContentWindow, piece: (RawSpan) -> ContentFlow,
        fill: (inout OutputRawSpan) throws(MacEncodingError) -> Int?
    ) throws(MacEncodingError) -> ContentWindow.Outcome {
        while true {
            try checkCancellation()
            // Unsafe: an output span over the scratch buffer. Safe: the buffer outlives it; finalized before it's read.
            var output = unsafe OutputRawSpan(buffer: scratch, initializedCount: 0)
            let read = try fill(&output)
            // Unsafe: ends the span's use of the buffer. Safe: made over it above.
            _ = unsafe output.finalize(for: scratch)
            guard let read else { return .continue }
            if read == 0 { continue }
            // Unsafe: the bytes just decoded, as a span. Safe: `read` bytes of the scratch are initialized and it's
            // this call's, alive while the span is.
            let chunk = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: scratch[..<read]))
            let outcome = window.give(chunk, to: piece)
            if outcome != .continue { return outcome }
        }
    }

    /// Memory for decoding: staging, then scratch.
    private static func withDecodingMemory<R>(
        stagingByteCount: Int, _ body: (UnsafeMutableRawBufferPointer, UnsafeMutableRawBufferPointer) throws(MacEncodingError) -> R
    ) throws(MacEncodingError) -> R {
        // Unsafe: memory this call owns, freed at its end, after the body's last use of it.
        let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: stagingByteCount + pieceSize, alignment: 16)
        defer { unsafe memory.deallocate() }
        // Unsafe: two disjoint parts of the memory. Safe: both within it.
        return try unsafe body(
            UnsafeMutableRawBufferPointer(rebasing: memory[..<stagingByteCount]), UnsafeMutableRawBufferPointer(rebasing: memory[stagingByteCount...])
        )
    }

    /// BinHex: the data fork, then the resource fork, decoded in the text's order.
    private static func readBinHex(
        _ selected: [(file: Int, fork: MacFork)], header: BinHex.Header, textStart: Int, in mapped: MappedFile,
        range: Range<Int>?, verifies: Bool,
        begin: (Int, MacFork) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, MacFork, ContentCheck<MacEncodingError>) -> ContentFlow
    ) throws(MacEncodingError) -> Bool {
        // Unsafe: the decoding memory's parts. Safe: owned by this call, which ends before they are freed.
        try unsafe withDecodingMemory(stagingByteCount: BinHexStream.stagingByteCount) { staging, scratch throws(MacEncodingError) -> Bool in
            // Unsafe: the decoder over the mapping and the staging memory. Safe: both outlive it (it ends with this call).
            var decoder = try unsafe BinHexDecoder(text: mapped.buffer(textStart..<mapped.count), staging: staging)
            decoder.readAhead(of: mapped, from: textStart)
            // Whether the data fork's CRC has been read.
            var dataFinished = false
            for (file, fork) in selected {
                let stop = try deliver(file, fork, begin: begin, end: end) { () throws(MacEncodingError) -> ContentCheck<MacEncodingError>? in
                    switch fork {
                    case .data:
                        var window = ContentWindow(range: range, size: header.dataLength)
                        if header.dataLength > 0, !window.wantsBytes { return .partialRange }
                        // Unsafe: the scratch buffer, to the pump. Safe: it is this read's, alive past the call.
                        let outcome = try unsafe pump(scratch: scratch, window: &window, piece: piece) { output throws(MacEncodingError) -> Int? in
                            decoder.dataRemaining == 0 ? nil : try decoder.readData(into: &output, count: scratch.count)
                        }
                        return try check(after: outcome, verifies: verifies) { () throws(MacEncodingError) in
                            guard verifies else { return .disabled }
                            dataFinished = true
                            return try decoder.finishDataReportingMismatch().map { .failed($0) } ?? .checked
                        }
                    case .resource:
                        // Unsafe: as the pump's. Safe: as there.
                        try unsafe dropData(&decoder, finished: &dataFinished, scratch: scratch)
                        var window = ContentWindow(range: range, size: header.resourceLength)
                        if header.resourceLength > 0, !window.wantsBytes { return .partialRange }
                        // Unsafe: the scratch buffer, to the pump. Safe: it is this read's, alive past the call.
                        let outcome = try unsafe pump(scratch: scratch, window: &window, piece: piece) { output throws(MacEncodingError) -> Int? in
                            decoder.resourceRemaining == 0 ? nil : try decoder.readResource(into: &output, count: scratch.count)
                        }
                        return try check(after: outcome, verifies: verifies) { () throws(MacEncodingError) in
                            guard verifies else { return .disabled }
                            return try decoder.finishResourceReportingMismatch().map { .failed($0) } ?? .checked
                        }
                    }
                }
                if stop { return true }
            }
            return false
        }
    }

    /// What's left of the data fork decoded and dropped, and its CRC read, so the resource fork is next.
    private static func dropData(
        _ decoder: inout BinHexDecoder, finished: inout Bool, scratch: UnsafeMutableRawBufferPointer
    ) throws(MacEncodingError) {
        guard !finished else { return }
        while decoder.dataRemaining > 0 {
            try checkCancellation()
            // Unsafe: an output span over the scratch buffer. Safe: the buffer outlives it; finalized right after.
            var output = unsafe OutputRawSpan(buffer: scratch, initializedCount: 0)
            _ = try decoder.readData(into: &output, count: scratch.count)
            // Unsafe: ends the span's use of the buffer. Safe: made over it above.
            _ = unsafe output.finalize(for: scratch)
        }
        _ = try decoder.finishDataReportingMismatch()
        finished = true
    }

    /// uuencode's and Base64's files: each decoded from its own section; a file the selection skips is never decoded.
    private static func readUUEncoded(
        _ selected: [(file: Int, fork: MacFork)], sections: [UUEncode.Section], in mapped: MappedFile,
        range: Range<Int>?, verifies: Bool,
        begin: (Int, MacFork) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, MacFork, ContentCheck<MacEncodingError>) -> ContentFlow
    ) throws(MacEncodingError) -> Bool {
        // Unsafe: the decoding memory's parts. Safe: owned by this call, which ends before they are freed.
        try unsafe withDecodingMemory(stagingByteCount: UUDecoder.stagingByteCount) { staging, scratch throws(MacEncodingError) -> Bool in
            for (file, fork) in selected {
                let stop = try deliver(file, fork, begin: begin, end: end) { () throws(MacEncodingError) -> ContentCheck<MacEncodingError>? in
                    guard fork == .data else { return .noContents }
                    // The size is known only decoded: the window clamps nothing, and a range ending inside the data is
                    // a partial one only if the data goes on, which the next decode says.
                    var window = ContentWindow(range: range, size: nil)
                    if !window.wantsBytes { return .partialRange }
                    // Unsafe: the decoder over the mapping and the staging memory. Safe: both outlive it (it ends here).
                    var decoder = unsafe UUDecoder(input: mapped.buffer(0..<mapped.count), section: sections[file], staging: staging)
                    decoder.readAhead(of: mapped)
                    // Unsafe: the scratch buffer, to the pump. Safe: it is this read's, alive past the call.
                    let outcome = try unsafe pump(scratch: scratch, window: &window, piece: piece) { output throws(MacEncodingError) -> Int? in
                        decoder.finished ? nil : try decoder.read(into: &output)
                    }
                    return try check(after: outcome, verifies: verifies) { verifies ? .noChecksum : .disabled }
                }
                if stop { return true }
            }
            return false
        }
    }
}
