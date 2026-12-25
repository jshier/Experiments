public import Bytes
import BytesCompression
import BytesCrypto

// Reading forks' contents into a consumer's bodies (Bytes' `ContentFlow`, `ContentCheck`, `ContentWindow`): the
// primitive NativeArchives' StuffIt adapter takes to its sinks. Synchronous: it decodes with the same `ForkReader` steps
// extraction's async loops use (`decodeStep`, `decipheredStep`, `decipherStep`, `streamStep`, `storedStreamStep`,
// `streamStart`), each one decoder call into the reader's buffer, and keeps only its loops around them (the window, the
// checks, the stream's forks). One pass per StuffIt X stream: its
// selected forks sorted by offset, the stream decoded once from its start up to the last of them, the bytes between
// them decoded into the reader's buffer and dropped.

/// A fork to read: an entry's position in ``StuffItArchive/entries`` and which of its forks.
public typealias StuffItForkSelection = (entry: Int, fork: StuffItFork.Kind)

extension StuffItArchive {
    /// Reads the forks `forks` names into the three bodies, each within `range`.
    ///
    /// Forks come in the order their data is in the archive, whatever the order of `forks` (duplicates are read once):
    /// those without bytes (a folder's, a fork the file doesn't have, an empty one) first, in archive order; then the
    /// rest by where their bytes are. Each StuffIt X stream is decoded once, from its start up to its last selected
    /// fork, the forks between them decoded and dropped (a fork two files share is read by a second pass). A stored
    /// classic or StuffIt 5 fork starts at `range`'s start. A symbolic link's data fork is its target.
    ///
    /// For each fork: `begin` with its entry's index and kind, then `piece` with its bytes within `range` (a decoded
    /// buffer at a time: up to 1 MiB, valid only during the call), then `end` with its check:
    /// - `.checked` or `.failed(…)` (``StuffItError/crcMismatch(_:expected:actual:)``, or
    ///   ``StuffItError/decoding(_:_:)`` for a size that isn't the header's or Arsenic's own checksum) once decoded to
    ///   its end: against its CRC-16, or for a StuffIt X fork that ends its stream the stream's CRC-32; `.noChecksum`
    ///   for a StuffIt X fork before its stream's end (as extraction, it isn't checked) and a Compact Pro resource fork read with its
    ///   file's data fork, whose check then covers both (read alone, either is checked by decoding the other after it); `.disabled` when `verifies`
    ///   is `false` (but for Arsenic's own checksum failing: the decoder checks it whatever `verifies` says, so its
    ///   `.failed` is reported anyway, as extraction throws it);
    /// - `.partialRange` when `range` ended before the fork did, or a stored fork was read from past its start;
    /// - `.skipped` when `begin` or `piece` answered `.skipEntry` (no more pieces for it);
    /// - `.noContents` for a folder or a fork the file doesn't have; an empty fork's is `.checked` (or `.failed`)
    ///   against its CRC-16, or `.noChecksum` without one (StuffIt X, Arsenic).
    ///
    /// A `.stop` from any body ends the read at once.
    ///
    /// - Parameters:
    ///   - forks: Entries' positions in ``entries`` and forks, in any order.
    ///   - range: The bytes of each fork to give (`nil`: all), clamped to the fork.
    ///   - verifies: Whether to check each fork decoded to its end.
    ///   - password: The password, for encrypted forks (as extraction takes it).
    ///   - begin: Called with a fork's entry and kind before its pieces: `.skipEntry` gives none of them.
    ///   - piece: Called with the fork's next bytes within `range`.
    ///   - end: Called with a fork's entry, kind, and check after its pieces.
    /// - Returns: `true` if a body answered `.stop`.
    /// - Throws: ``StuffItError/cancelled`` when the task is cancelled (checked between forks and every MiB decoded);
    ///   before anything of a fork is given: ``StuffItError/passwordRequired(_:)``,
    ///   ``StuffItError/incorrectPassword(_:)``, ``StuffItError/encrypted(_:)``, ``StuffItError/unsupportedMethod(_:_:)``,
    ///   ``StuffItError/invalidHeader(_:)``; while it's given: ``StuffItError/truncated(_:)``,
    ///   ``StuffItError/decoding(_:_:)``; each named after the fork's entry (decoding between StuffIt X forks: the last
    ///   fork given its start, or before any, the stream's first selected fork).
    public func readContents(
        of forks: some Collection<StuffItForkSelection>, range: Range<Int>? = nil, verifies: Bool = true, password: String? = nil,
        begin: (Int, StuffItFork.Kind) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, StuffItFork.Kind, ContentCheck<StuffItError>) -> ContentFlow
    ) throws(StuffItError) -> Bool {
        try readContents(
            of: forks, range: range, verifies: verifies, password: password, streamStarted: { _ in }, begin: begin, piece: piece, end: end
        )
    }

    /// ``readContents(of:range:verifies:password:begin:piece:end:)``, calling `streamStarted` with a StuffIt X stream's
    /// index each time its decoding starts: for tests that a stream is decoded once.
    package func readContents(
        of forks: some Collection<StuffItForkSelection>, range: Range<Int>?, verifies: Bool, password: String?,
        streamStarted: (Int) -> Void,
        begin: (Int, StuffItFork.Kind) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, StuffItFork.Kind, ContentCheck<StuffItError>) -> ContentFlow
    ) throws(StuffItError) -> Bool {
        var selected: [SelectedFork] = []
        selected.reserveCapacity(forks.count)
        for (entry, kind) in forks {
            precondition(records.indices.contains(entry), "an index of the archive's entries")
            let record = records[entry]
            let fork = record.isDirectory ? nil : kind == .data ? record.dataFork : record.resourceFork
            selected.append(SelectedFork(entry: entry, kind: kind, fork: fork))
        }
        selected.sort { $0.precedes($1) }
        var reader = ContentReader(archive: self, range: range, verifies: verifies, password: password.map(Self.secretPassword))
        var cursor = 0
        while cursor < selected.count {
            let item = selected[cursor]
            if let fork = item.fork, fork.stream >= 0, fork.size > 0 {
                var last = cursor + 1
                while last < selected.count, let next = selected[last].fork, next.stream == fork.stream, next.size > 0 {
                    last += 1
                }
                if try reader.read(stream: Int(fork.stream), selected[cursor..<last], streamStarted: streamStarted, begin: begin, piece: piece, end: end) {
                    return true
                }
                cursor = last
                continue
            }
            cursor += 1
            if cursor > 1, selected[cursor - 2].isSame(as: item) { continue }
            if Task.isCancelled { throw .cancelled }
            // Compact Pro: a resource fork right before its file's data fork is checked with it.
            let isFirstOfTwo = item.kind == .resource && cursor < selected.count && selected[cursor].entry == item.entry && selected[cursor].kind == .data
            if try reader.read(item, isFirstOfTwo: isFirstOfTwo, begin: begin, piece: piece, end: end) { return true }
        }
        return false
    }
}

/// A fork asked for: `fork` is `nil` for a folder or a fork the file doesn't have.
struct SelectedFork {
    let entry: Int
    let kind: StuffItFork.Kind
    let fork: StuffItFork?

    /// Without bytes to decode.
    var isEmpty: Bool { fork.map { $0.size == 0 } ?? true }

    func isSame(as other: SelectedFork) -> Bool { entry == other.entry && kind == other.kind }

    /// Data order: forks without bytes first, by entry (the resource fork first, as the archive stores them); then by
    /// stream (classic and StuffIt 5: none) and offset.
    func precedes(_ other: SelectedFork) -> Bool {
        let order = kind == .resource ? 0 : 1, otherOrder = other.kind == .resource ? 0 : 1
        switch (isEmpty, other.isEmpty) {
        case (true, false): return true
        case (false, true): return false
        case (true, true): return (entry, order) < (other.entry, otherOrder)
        case (false, false):
            let one = fork!, two = other.fork!
            return (Int(one.stream), one.offset, entry, order) < (Int(two.stream), two.offset, other.entry, otherOrder)
        }
    }
}

/// One read's decoder and buffers (a ``ForkReader``'s, made once and reused by every fork), its range, and its
/// password.
private struct ContentReader: ~Copyable {
    let archive: StuffItArchive
    let range: Range<Int>?
    let verifies: Bool
    let password: SecretBytes?
    var reader = ForkReader()
    /// A Compact Pro file's entry and its resource fork's CRC-32, once that's been decoded whole: for its data fork's check.
    var resourceFork: (entry: Int, crc: UInt32)?

    init(archive: StuffItArchive, range: Range<Int>?, verifies: Bool, password: SecretBytes?) {
        self.archive = archive
        self.range = range
        self.verifies = verifies
        self.password = password
    }

    typealias Check = ContentCheck<StuffItError>

    /// `check` with a failure named after the entry at `entry` (made only for a failure).
    func named(_ check: Check, entry: Int) -> Check {
        guard case let .failed(error) = check else { return check }
        return .failed(error.named(archive.entries.path(of: entry)))
    }

    /// A fork outside StuffIt X streams, or one without bytes: refused before `begin` if it can't be read, else its
    /// start, its pieces, its end.
    ///
    /// - Parameter isFirstOfTwo: The file's data fork is read next: a Compact Pro resource fork leaves the check to it.
    /// - Returns: `true` if a body answered `.stop`.
    mutating func read(
        _ item: SelectedFork, isFirstOfTwo: Bool,
        begin: (Int, StuffItFork.Kind) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, StuffItFork.Kind, Check) -> ContentFlow
    ) throws(StuffItError) -> Bool {
        let archive = archive, verifies = verifies
        do throws(StuffItError) {
            guard let fork = item.fork else {
                return ContentFlow.giveEntryWithoutBytes(
                    begin: { begin(item.entry, item.kind) }, check: { Check.noContents }, end: { end(item.entry, item.kind, $0) }
                )
            }
            // As extraction refuses it: encrypted without the password, a method without a decoder.
            var cipher = try StuffItExtractor.checkedCipher(fork, in: archive, password: password)
            // (`read` below has a copy, and clears it.)
            defer { if cipher != nil { secureZero(&cipher) } }
            if fork.size == 0 {
                // The CRC-16 of no bytes is 0, and so is Compact Pro's CRC-32 of two empty forks (of one, the other fork's says more).
                // StuffIt X's and Arsenic's aren't of the fork.
                let expected: UInt32? = if archive.format == .compactPro {
                    archive.records[item.entry].resourceFork == nil ? fork.fileCRC : nil
                } else {
                    fork.stream >= 0 || fork.method == .arsenic ? nil : UInt32(fork.crc)
                }
                let matched = expected.map { $0 == 0 }
                return ContentFlow.giveEntryWithoutBytes(
                    begin: { begin(item.entry, item.kind) },
                    check: {
                        Check.wholeEntry(verifies: verifies, matched: matched) {
                            .crcMismatch(archive.entries.path(of: item.entry), expected: expected ?? 0, actual: 0)
                        }
                    },
                    end: { end(item.entry, item.kind, $0) }
                )
            }
            return try read(fork, of: item, isFirstOfTwo: isFirstOfTwo, cipher: cipher, begin: begin, piece: piece, end: end)
        } catch {
            if case .cancelled = error { throw error }
            throw error.named(archive.entries.path(of: item.entry))
        }
    }

    /// A classic or StuffIt 5 fork with bytes, a decoded buffer at a time by the ``ForkReader``'s steps (errors
    /// unnamed). `cipher` is an encrypted fork's, derived once by the check before.
    mutating func read(
        _ fork: StuffItFork, of item: SelectedFork, isFirstOfTwo: Bool, cipher: ForkCipher?,
        begin: (Int, StuffItFork.Kind) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, StuffItFork.Kind, Check) -> ContentFlow
    ) throws(StuffItError) -> Bool {
        // The archive's end, not the mapping's: a wrapper's bytes after it aren't the fork's.
        guard fork.offset + fork.packedSize <= archive.range.upperBound else { throw .truncated("the data of ''") }
        // The mapping in a local: a span of `self.archive`'s would hold `self` through the mutating calls below.
        let file = archive.file
        let input = file.bytes.extracting(fork.offset..<(fork.offset + fork.packedSize))
        // Everything that can refuse the fork, before its start is given.
        var packedCount = fork.packedSize, plainCount = fork.packedSize
        if fork.isEncrypted {
            // Classic: the key after the compressed bytes, whole 8-byte blocks, the last one padded.
            if archive.format == .classic {
                packedCount -= 16
                plainCount = packedCount - fork.padding
                guard packedCount % 8 == 0, plainCount >= 0 else { throw .invalidHeader("encryption of ''") }
            }
        }
        var format: DecompressionFormat?
        if fork.method == .stored {
            guard (fork.isEncrypted ? plainCount : fork.packedSize) == fork.size else { throw .invalidHeader("sizes of stored ''") }
        } else {
            guard let known = fork.decompression else {
                throw .unsupportedMethod(fork.method, "")
            }
            format = known
        }
        switch begin(item.entry, item.kind) {
        case .stop: return true
        case .skipEntry: return end(item.entry, item.kind, .skipped) == .stop
        case .continue: break
        }
        var window = ContentWindow(range: range, size: fork.size)
        guard window.wantsBytes else { return end(item.entry, item.kind, .partialRange) == .stop }
        // Arsenic's stream checks its own CRC-32 (`.checksumMismatch`); its header's CRC-16 isn't one.
        let isCompactPro = archive.format == .compactPro
        let checksums = verifies && fork.method != .arsenic && !isCompactPro
        var fileCRC = CRC32()
        var crc = CRC16ARC()
        var outcome = ContentWindow.Outcome.continue
        var failure: StuffItError?
        var sought = false
        // Unsafe: the reader's buffer. Safe: it outlives this call; reached only through the spans below.
        let buffer = unsafe reader.buffer
        do throws(StuffItError) {
            if var cipher {
                defer { secureZero(&cipher) }
                let packed = input.extracting(..<packedCount)
                // Unsafe: the reader's buffer for deciphered bytes. Safe: it outlives this call (freed with the reader);
                // reached only through the steps and the views below. Pointer copies in locals keep the views
                // independent of the mutating step calls.
                let plain = unsafe reader.plainBuffer()
                var state = ForkReader.Deciphering()
                if let format {
                    try rethrowing(as: { StuffItError.decoding($0, "") }) { () throws(BytesError) in try reader.decompressor.reset(for: format) }
                    while outcome == .continue {
                        if Task.isCancelled { throw .cancelled }
                        reader.readAhead.advance(file, from: fork.offset + state.deciphered, to: fork.offset + packedCount)
                        // Unsafe: the step deciphers into `plain` and moves its unconsumed bytes. Safe: within `plain`
                        // (`region` checks; the move is `held - consumed` bytes, consumed ≤ valid ≤ held).
                        let step = try unsafe reader.decipheredStep(packed, plainCount: plainCount, plain: plain, state: &state, cipher: &cipher, path: "")
                        if step.count > 0 {
                            // Unsafe: a view of the bytes just decoded. Safe: `count` bytes initialized; the view ends with the call.
                            let chunk = unsafe buffer.bytes.extracting(..<step.count)
                            if checksums { crc.update(chunk) }
                            outcome = window.give(chunk, to: piece)
                        }
                        if step.ends { break }
                    }
                } else {
                    // Unsafe: the step deciphers into `plain`. Safe: within `plain` (`region` checks), past `held`.
                    while outcome == .continue,
                          let valid = unsafe ForkReader.decipherStep(packed, plainCount: plainCount, into: plain, state: &state, cipher: &cipher) {
                        if Task.isCancelled { throw .cancelled }
                        reader.readAhead.advance(file, from: fork.offset + state.deciphered, to: fork.offset + packedCount)
                        // Unsafe: a view of the bytes just deciphered. Safe: `valid` bytes initialized; the view ends with the call.
                        let chunk = unsafe plain.bytes.extracting(..<valid)
                        if checksums { crc.update(chunk) }
                        outcome = window.give(chunk, to: piece)
                    }
                }
            } else if let format {
                try rethrowing(as: { StuffItError.decoding($0, "") }) { () throws(BytesError) in try reader.decompressor.reset(for: format) }
                var consumed = 0
                while outcome == .continue {
                    if Task.isCancelled { throw .cancelled }
                    reader.readAhead.advance(file, from: fork.offset + consumed, to: fork.offset + fork.packedSize)
                    let step = try reader.decodeStep(input, consumed: &consumed, path: "")
                    if step.count > 0 {
                        // Unsafe: a view of the bytes just decoded. Safe: `count` bytes initialized; the view ends with the call.
                        let chunk = unsafe buffer.bytes.extracting(..<step.count)
                        if checksums { crc.update(chunk) }
                        if isCompactPro, verifies { fileCRC.update(chunk) }
                        outcome = window.give(chunk, to: piece)
                    }
                    if step.ends { break }
                }
            } else {
                // Stored: read from the range's start (its CRC can't be checked then).
                var start = window.firstWantedOffset
                if start > 0 {
                    window.skip(to: start)
                    sought = true
                }
                while start < fork.size {
                    if Task.isCancelled { throw .cancelled }
                    reader.readAhead.advance(file, from: fork.offset + start, to: fork.offset + fork.size)
                    let chunk = input.extracting(start..<min(fork.size, start + ForkReader.pieceSize))
                    if checksums, !sought { crc.update(chunk) }
                    start += chunk.byteCount
                    outcome = window.give(chunk, to: piece)
                    if outcome != .continue { break }
                }
            }
        } catch {
            // Arsenic's own checksum: the fork's check fails; the read goes on.
            guard case .decoding(.checksumMismatch, _) = error, fork.method == .arsenic else { throw error }
            failure = error
        }
        let decoded = window.decoded, verifies = verifies
        // Compact Pro's one CRC for both forks: the other is decoded for it if it hasn't been and won't be.
        let shared: Check? = isCompactPro && verifies && outcome == .continue
            ? try sharedCheck(of: item, fork, crc: fileCRC.value, isFirstOfTwo: isFirstOfTwo) : nil
        let check = Check.ending(outcome) {
            // Arsenic's own checksum, which its decoder checks anyway: the bytes are known wrong, verifying or not.
            if let failure { return .failed(failure) }
            guard verifies else { return .disabled }
            if let shared { return shared }
            if decoded != fork.size { return .failed(.decoding(.mismatch, "")) }
            if sought { return .partialRange }
            return .wholeEntry(verifies: true, matched: fork.method == .arsenic || crc.value == fork.crc) {
                .crcMismatch("", expected: UInt32(fork.crc), actual: UInt32(crc.value))
            }
        }
        guard let check else { return true }
        return end(item.entry, item.kind, named(check, entry: item.entry)) == .stop
    }

    /// The check of a Compact Pro fork decoded whole, whose bytes' CRC-32 is `crc`: with its file's other fork's, by the CRC the two
    /// share; `.noChecksum` for a resource fork whose data fork is read next, and checked with it.
    ///
    /// - Throws: ``StuffItError/cancelled``. (The other fork failing to decode is this one's failed check:
    ///   ``StuffItError/otherForkUnreadable(_:)``.)
    private mutating func sharedCheck(of item: SelectedFork, _ fork: StuffItFork, crc: UInt32, isFirstOfTwo: Bool) throws(StuffItError) -> Check {
        let record = archive.records[item.entry]
        if item.kind == .resource {
            resourceFork = (item.entry, crc)
            if isFirstOfTwo { return .noChecksum }
        }
        let resourceCRC: UInt32, dataCRC: UInt32
        do throws(StuffItError) {
            if item.kind == .resource {
                resourceCRC = crc
                dataCRC = try record.dataFork.map { fork throws(StuffItError) in try reader.checksum(of: fork, in: archive) } ?? 0
            } else {
                dataCRC = crc
                resourceCRC = if let resourceFork, resourceFork.entry == item.entry {
                    resourceFork.crc
                } else {
                    try record.resourceFork.map { fork throws(StuffItError) in try reader.checksum(of: fork, in: archive) } ?? 0
                }
            }
        } catch {
            if error == .cancelled { throw error }
            return .failed(.otherForkUnreadable(""))
        }
        let actual = CRC32.combine(resourceCRC, dataCRC, secondLength: record.dataFork?.size ?? 0)
        return .wholeEntry(verifies: true, matched: actual == fork.fileCRC) {
            ForkReader.mismatch(resourceFork: record.resourceFork, dataFork: record.dataFork, expected: fork.fileCRC, actual: actual)
        }
    }

    // MARK: StuffIt X

    /// A StuffIt X stream's selected forks (sorted by offset, each with bytes, perhaps repeated): refused before
    /// anything is given if one can't be read; then the stream decoded from its start once per pass, a pass taking the
    /// forks that don't overlap (all of them, but for forks two files share).
    ///
    /// - Returns: `true` if a body answered `.stop`.
    mutating func read(
        stream index: Int, _ group: ArraySlice<SelectedFork>,
        streamStarted: (Int) -> Void,
        begin: (Int, StuffItFork.Kind) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, StuffItFork.Kind, Check) -> ContentFlow
    ) throws(StuffItError) -> Bool {
        var named = group[group.startIndex].entry
        do throws(StuffItError) {
            for item in group {
                named = item.entry
                try StuffItExtractor.check(item.fork, in: archive, password: password)
            }
            named = group[group.startIndex].entry
            // Forks that overlap one before them (copies, or a fork read twice): a later pass (rare; an array then).
            var reach = 0, overlaps = false
            for position in group.indices {
                // A repeat (sorted next to its first) is read once, by `StreamForks`.
                if position > group.startIndex, group[position - 1].isSame(as: group[position]) { continue }
                let fork = group[position].fork!
                if fork.offset < reach {
                    overlaps = true
                    break
                }
                reach = fork.offset + fork.size
            }
            if !overlaps {
                return try decode(stream: index, group, named: &named, streamStarted: streamStarted, begin: begin, piece: piece, end: end)
            }
            var rest = Array(group)
            while !rest.isEmpty {
                var pass: [SelectedFork] = [], later: [SelectedFork] = []
                reach = 0
                for item in rest {
                    if let last = pass.last, last.isSame(as: item) { continue }
                    let fork = item.fork!
                    if fork.offset < reach {
                        later.append(item)
                    } else {
                        pass.append(item)
                        reach = fork.offset + fork.size
                    }
                }
                if try decode(stream: index, pass[...], named: &named, streamStarted: streamStarted, begin: begin, piece: piece, end: end) {
                    return true
                }
                rest = later
            }
            return false
        } catch {
            if case .cancelled = error { throw error }
            throw error.named(archive.entries.path(of: named))
        }
    }

    /// One pass over a stream: `group` doesn't overlap (but for repeats of a fork, read once). Errors unnamed; `named`
    /// is the entry they're named after: the fork being read, else the last one given its start (between forks), else
    /// the pass's first (before any: its start isn't given then).
    mutating func decode(
        stream index: Int, _ group: ArraySlice<SelectedFork>, named: inout Int,
        streamStarted: (Int) -> Void,
        begin: (Int, StuffItFork.Kind) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, StuffItFork.Kind, Check) -> ContentFlow
    ) throws(StuffItError) -> Bool {
        let stream = archive.streams[index]
        let method = group[group.startIndex].fork!.method
        let format = try ForkReader.format(of: stream, method: method, path: "")
        var stopsAt = 0
        for item in group {
            stopsAt = max(stopsAt, item.fork!.offset + item.fork!.size)
        }
        // The CRC covers the stream: kept when a selected fork ends it.
        let checksums = verifies && stream.crc != nil && stopsAt == stream.size
        var forks = StreamForks(archive: archive, group: group, range: range, verifies: verifies, stream: stream)
        let file = archive.file
        let bytes = file.bytes
        let blocks = stream.blocks
        // The coding's parameters, before its bytes.
        let (parameters, startCursor) = try ForkReader.streamStart(of: stream, method: method, in: bytes, path: "")
        streamStarted(index)
        var crc = CRC32()
        var position = 0
        // Unsafe: the reader's buffer. Safe: it outlives this call; reached only through the spans below.
        let buffer = unsafe reader.buffer
        reader.readOn(file, blocks: blocks, at: startCursor)
        if format == nil {
            // RC4 over the stored bytes (StuffIt X's "obscured": a one-byte key), from the stream's first byte.
            var rc4 = ForkReader.obscuredCipher(method: method, parameters: parameters)
            var cursor = startCursor
            while position < stopsAt, !forks.isDone,
                  let from = reader.storedStreamStep(bytes, blocks: blocks, cursor: &cursor, limit: stopsAt - position, rc4: &rc4) {
                if Task.isCancelled { throw .cancelled }
                reader.readOn(file, blocks: blocks, at: cursor)
                // Unsafe: the bytes the step deciphered into the buffer. Safe: `count` bytes initialized; the view ends with
                // this iteration.
                let chunk = rc4 == nil ? bytes.extracting(from.start..<(from.start + from.count)) : unsafe buffer.bytes.extracting(..<from.count)
                if checksums { crc.update(chunk) }
                if forks.give(chunk, at: position, crc: crc.value, named: &named, begin: begin, piece: piece, end: end) { return true }
                position += from.count
            }
        } else if let format {
            try rethrowing(as: { StuffItError.decoding($0, "") }) { () throws(BytesError) in try reader.decompressor.reset(for: format) }
            var at = ForkReader.StreamPosition(cursor: startCursor)
            // The carry's storage, moved here while it's input (a span of `reader.carry` couldn't outlive its access).
            var staged: [UInt8] = []
            swap(&staged, &reader.carry)
            defer { swap(&staged, &reader.carry) }
            while position < stopsAt, !forks.isDone {
                if Task.isCancelled { throw .cancelled }
                reader.readOn(file, blocks: blocks, at: at.cursor)
                let step = try reader.streamStep(bytes, blocks: blocks, at: &at, staged: &staged, path: "")
                let count = step.count
                if count > 0 {
                    // Unsafe: a view of the bytes just decoded. Safe: `count` bytes initialized; the view ends with the call.
                    let chunk = unsafe buffer.bytes.extracting(..<count)
                    if checksums { crc.update(chunk.extracting(..<max(0, min(count, stream.size - position)))) }
                    if forks.give(chunk, at: position, crc: crc.value, named: &named, begin: begin, piece: piece, end: end) { return true }
                    position += count
                }
                if step.ends { break }
            }
        }
        // A fork the stream ended before.
        guard forks.isDone else { throw .truncated("the data of ''") }
        return false
    }
}

/// A pass's forks of one stream, given the decoded stream a buffer at a time: each one's start when its first byte
/// arrives, its bytes within the range, its end when its last byte arrives (or its range ends, or it's skipped).
private struct StreamForks {
    let archive: StuffItArchive
    let group: ArraySlice<SelectedFork>
    let range: Range<Int>?
    let verifies: Bool
    let stream: StuffItX.Stream
    /// The fork being read, or the next one.
    var next: Int
    /// The fork being read's window, `nil` before its start.
    var window: ContentWindow?

    init(archive: StuffItArchive, group: ArraySlice<SelectedFork>, range: Range<Int>?, verifies: Bool, stream: StuffItX.Stream) {
        self.archive = archive
        self.group = group
        self.range = range
        self.verifies = verifies
        self.stream = stream
        next = group.startIndex
    }

    /// Every fork ended: decoding can stop.
    var isDone: Bool { next == group.endIndex }

    /// Gives `chunk`, the stream's bytes at `position`, to the forks it holds bytes of; `crc` is the stream's CRC-32
    /// through the chunk (when a selected fork ends the stream).
    ///
    /// - Returns: `true` if a body answered `.stop`.
    mutating func give(
        _ chunk: RawSpan, at position: Int, crc: UInt32, named: inout Int,
        begin: (Int, StuffItFork.Kind) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, StuffItFork.Kind, ContentCheck<StuffItError>) -> ContentFlow
    ) -> Bool {
        let chunkEnd = position + chunk.byteCount
        while next < group.endIndex {
            let item = group[next]
            let fork = item.fork!
            let start = fork.offset, forkEnd = fork.offset + fork.size
            if window == nil {
                // A repeat of the fork just read.
                if next > group.startIndex, group[next - 1].isSame(as: item) {
                    next += 1
                    continue
                }
                guard start < chunkEnd else { return false }
                // Errors from here on are this fork's: it's given its start now.
                named = item.entry
                switch begin(item.entry, item.kind) {
                case .stop: return true
                case .skipEntry:
                    next += 1
                    if end(item.entry, item.kind, .skipped) == .stop { return true }
                    continue
                case .continue: break
                }
                let opened = ContentWindow(range: range, size: fork.size)
                guard opened.wantsBytes else {
                    next += 1
                    if end(item.entry, item.kind, .partialRange) == .stop { return true }
                    continue
                }
                window = opened
            }
            let wanted = ForkReader.overlap(start..<forkEnd, pieceAt: position, count: chunk.byteCount)
            let outcome = wanted.isEmpty ? .continue : window!.give(chunk.extracting(wanted), to: piece)
            // Decoded to its end once the chunk holds its last byte.
            if outcome == .continue, forkEnd > chunkEnd { return false }
            let verifies = verifies, stream = stream, archive = archive
            let check = ContentCheck<StuffItError>.ending(outcome) {
                // Only a fork ending the stream is checked: by the stream's CRC-32, after its size (the decoder gave no
                // bytes past it).
                guard forkEnd == stream.size, let expected = stream.crc else { return verifies ? .noChecksum : .disabled }
                if verifies, chunkEnd != stream.size { return .failed(.decoding(.mismatch, archive.entries.path(of: item.entry))) }
                return .wholeEntry(verifies: verifies, matched: crc == expected) {
                    .crcMismatch(archive.entries.path(of: item.entry), expected: expected, actual: crc)
                }
            }
            guard let check else { return true }
            window = nil
            next += 1
            if end(item.entry, item.kind, check) == .stop { return true }
        }
        return false
    }
}
