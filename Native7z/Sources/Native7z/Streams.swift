internal import Bytes
internal import BytesCrypto
internal import Disk

/// A stream of bytes in a folder's coder graph: a coder's output.
///
/// Coders pull from their inputs a buffer at a time (an existential call per buffer, never per byte).
package protocol ByteStream: AnyObject {
    /// Appends the stream's next bytes to `output`: at least one while the stream has any and `output` has room.
    ///
    /// - Returns: `false` once the stream has nothing more (nothing was appended).
    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool
}

/// Whether keys may be on the stack below: what an AES stream's calls leave there. One per ``FolderDecoder``, shared with its AES streams.
package final class KeyResidue {
    package internal(set) var isThere = false

    package init() {}
}

/// A folder's data: its main coder's output.
package struct FolderStream {
    let stream: any ByteStream
    /// The folder decoder's; `nil` where it has never decrypted anything.
    let residue: KeyResidue?

    package init(stream: any ByteStream, residue: KeyResidue?) {
        self.stream = stream
        self.residue = residue
    }

    /// Decodes into `output` until it's full or the stream ends, then clears what decrypting left on the stack. Each time, and not once at the stream's end: a
    /// caller that suspends before the next call may make it on another thread, and this one's stack would stay as it is.
    package func fill(_ output: inout OutputRawSpan) throws(SevenZipError) {
        defer {
            if let residue, residue.isThere {
                eraseDeadStack()
                residue.isThere = false
            }
        }
        while output.freeCapacity > 0, try stream.read(into: &output) {}
    }
}

/// Where a coder reads its input: a pack stream in the mapped archive (all of it available at once, read in place),
/// or another coder's output, staged in a buffer.
///
/// A pack stream that a set's volumes cut is read in place too, a volume at a time. Around each cut, ``fill()`` gathers
/// what's unconsumed with the bytes after it in the staging buffer, so a coder that needs several bytes at once (a unit,
/// a block) gets them together, and goes back to the mapping past it.
///
/// Decoders that work a unit at a time (BytesCompression's: a unit is consumed only once all of it is there) get the
/// unconsumed bytes back with the next ones after them: the staging buffer is compacted before each fill, and is
/// larger than any decoder's unit (xz's 65,542 bytes the largest).
package final class StreamInput {
    static let stagingCapacity = 256 << 10

    /// The mapping being read in place; `nil` while the staging buffer is read.
    private var file: MappedFile?
    /// The pack stream's bytes still to read, in the mapping.
    private var mapped: Range<Int> = 0..<0
    /// A pack stream cut by volumes: the volumes (`nil` for one in a single mapping), and its bytes past those at hand.
    private var parts: MappedParts?
    private var rest: Range<Int> = 0..<0
    private var upstream: any ByteStream?
    private var staging: RawStorage?
    private var start = 0
    private var end = 0
    private var upstreamDone = false
    /// What comes after the upstream's output, a few KiB at most; empty once it's staged.
    private var tail: [UInt8] = []
    /// The place in the mapping from which there's more to ask the kernel for (`MappedFile.readAhead`), and within what.
    private var next = 0
    private var within: Range<Int> = 0..<0
    /// This input and those beside it read all of the archive's streams between them (`MappedFile.ReadAhead.readsWhole`).
    private var readsWhole = false

    init() {}

    /// Reads on in `run`, whose bytes are asked for as they're consumed.
    private func enter(_ run: MappedParts.Part) {
        file = run.file
        mapped = run.range
        within = readsWhole ? 0..<run.file.count : run.range
        next = run.range.lowerBound
    }

    /// Reads a pack stream, `range` of the mapped archive, with others that read all of the archive's between them
    /// (`readsWhole`) or on its own.
    func reset(_ archive: MappedParts, range: Range<Int>, readsWhole: Bool) {
        self.readsWhole = readsWhole
        let run = archive.run(at: range)
        enter(run)
        rest = (range.lowerBound + run.range.count)..<range.upperBound
        parts = rest.isEmpty ? nil : archive
        upstream = nil
        start = 0
        end = 0
        upstreamDone = rest.isEmpty
    }

    /// Reads another coder's output, then `tail`, which the staging buffer holds.
    package func reset(upstream: any ByteStream, tail: [UInt8] = []) {
        self.tail = tail
        file = nil
        mapped = 0..<0
        parts = nil
        rest = 0..<0
        self.upstream = upstream
        if staging == nil { staging = RawStorage(byteCount: Self.stagingCapacity) }
        start = 0
        end = 0
        upstreamDone = false
    }

    /// Drops the references (the archive's mapping, other coders) between folders.
    func clear() {
        file = nil
        parts = nil
        rest = 0..<0
        upstream = nil
        mapped = 0..<0
        start = 0
        end = 0
    }

    /// The bytes not consumed yet that are at hand (not counting what a fill would bring).
    var availableCount: Int { file != nil ? mapped.count : end - start }

    /// Whether everything has been consumed and nothing more will come.
    var isExhausted: Bool { availableCount == 0 && upstreamDone }

    /// Calls `body` with the unconsumed bytes at hand; it returns how many it consumed, and its result.
    func consume<R>(_ body: (RawSpan) throws(SevenZipError) -> (consumed: Int, result: R)) throws(SevenZipError) -> R {
        if let file {
            // One comparison a call (`ReadAhead`'s own several cost 0.8 to 3.6% of an extraction: RESULTS.md).
            if mapped.lowerBound >= next, !mapped.isEmpty { ask(file) }
            // Unsafe: the mapping's bytes in `mapped`, within the file (pack streams are checked against the file's size
            // when the header is read). Safe: `file` keeps the mapping alive past this call, and the span ends with it.
            let buffer = unsafe file.buffer(mapped)
            let span = unsafe RawSpan(_unsafeBytes: buffer)
            let (consumed, result) = try body(span)
            precondition(consumed >= 0 && consumed <= mapped.count, "consumed more than the input")
            mapped = (mapped.lowerBound + consumed)..<mapped.upperBound
            return result
        }
        guard let storage = staging else {
            let (_, result) = try body(RawSpan())
            return result
        }
        let span = storage.bytes(start..<end)
        let (consumed, result) = try body(span)
        precondition(consumed >= 0 && consumed <= end - start, "consumed more than the input")
        start += consumed
        return result
    }

    /// Asks for what comes after the bytes at hand, in the volumes after this one too.
    @inline(never)
    private func ask(_ file: MappedFile) {
        next = file.readAhead(at: mapped.lowerBound, within: within)
        parts?.readAhead(rest.lowerBound, to: rest.upperBound, from: rest.lowerBound - mapped.count, readsWhole: readsWhole)
    }

    /// The bytes gathered around a volume's end: twice the largest unit a decoder may need whole (65,542 bytes), so one
    /// gather always lets it go on.
    static let gatheredCount = 128 << 10

    /// ``fill()`` for a pack stream cut by volumes: the next bytes in place when enough of them lie together after what's
    /// unconsumed (or all that's left does), else gathered.
    ///
    /// - Returns: Whether there's more at hand than there was.
    private func fillFromParts(_ parts: MappedParts) -> Bool {
        guard !rest.isEmpty else { return false }
        let unconsumed = availableCount
        let position = rest.lowerBound - unconsumed
        let left = position..<rest.upperBound
        let run = parts.run(at: left)
        let count: Int
        if run.range.count > unconsumed, run.range.count >= Self.gatheredCount || run.range.count == left.count {
            enter(run)
            count = run.range.count
        } else {
            if staging == nil { staging = RawStorage(byteCount: Self.stagingCapacity) }
            let storage = staging!
            count = min(left.count, unconsumed + Self.gatheredCount, storage.byteCount)
            // Unsafe: the staging buffer's bytes, written over. Safe: `count` is within it, this input its only user; the
            // bytes come from the mappings, never from the buffer, so what's unconsumed in it is only written again.
            unsafe storage.withOutputRawSpan(overwriting: 0..<count) { parts.copyBytes(position..<(position + count), into: &$0) }
            file = nil
            mapped = 0..<0
            start = 0
            end = count
        }
        rest = (position + count)..<rest.upperBound
        upstreamDone = rest.isEmpty
        return count > unconsumed
    }

    /// Brings more input: compacts what's unconsumed to the front of the staging buffer, then reads from the
    /// upstream coder until the buffer is full or it ends.
    ///
    /// - Returns: `false` if nothing more came (the input has ended).
    func fill() throws(SevenZipError) -> Bool {
        if let parts { return fillFromParts(parts) }
        guard let upstream, let storage = staging, !upstreamDone else { return false }
        if start > 0 {
            let count = end - start
            if count > 0 {
                // Unsafe: the staging buffer's own bytes moved to its front (`memmove`), its owner the only user.
                unsafe storage.base.copyMemory(from: storage.base + start, byteCount: count)
            }
            start = 0
            end = count
        }
        guard end < storage.byteCount else { return true }
        let before = end
        while end < storage.byteCount {
            let more = try unsafe storage.withOutputRawSpan(overwriting: end..<storage.byteCount) { output throws(SevenZipError) -> Bool in
                let more = try upstream.read(into: &output)
                end += output.byteCount
                return more
            }
            if !more {
                // The tail once there's room for it: else at the next fill, whose upstream has nothing more either.
                guard storage.byteCount - end >= tail.count else { break }
                if !tail.isEmpty {
                    let tail = tail
                    // Unsafe: the staging buffer's bytes, written. Safe: within it (above), this input its only user.
                    unsafe storage.withOutputRawSpan(overwriting: end..<(end + tail.count)) { output in
                        let span = tail.span
                        output.append(copying: span.bytes)
                    }
                    end += tail.count
                    self.tail = []
                }
                upstreamDone = true
                break
            }
            // One read is enough to make progress; more fills the buffer for fewer calls.
            if end - before >= 64 << 10 { break }
        }
        return end > before
    }

    /// Copies up to `output`'s room of input into it (a coder that only copies: Copy, AES's ciphertext).
    func copy(into output: inout OutputRawSpan) throws(SevenZipError) -> Int {
        try consume { span throws(SevenZipError) -> (consumed: Int, result: Int) in
            let count = min(span.byteCount, output.freeCapacity)
            output.append(copying: span.extracting(0..<count))
            return (count, count)
        }
    }
}

/// A coder's output read straight from the archive: the Copy coder over a pack stream.
final class CopyStream: ByteStream {
    let input = StreamInput()
    private var remaining = 0

    func reset(size: Int) {
        remaining = size
    }

    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard remaining > 0 else { return false }
        guard output.freeCapacity > 0 else { return true }
        while true {
            if input.availableCount == 0, try !(input.fill()) {
                throw .decoding(.insufficientData, "")
            }
            let limit = min(remaining, output.freeCapacity)
            let copied = try input.consume { span throws(SevenZipError) -> (consumed: Int, result: Int) in
                let count = min(span.byteCount, limit)
                output.append(copying: span.extracting(0..<count))
                return (count, count)
            }
            remaining -= copied
            if copied > 0 { return true }
        }
    }
}
