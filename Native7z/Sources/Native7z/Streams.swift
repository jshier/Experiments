internal import Bytes
internal import Disk

/// A stream of bytes in a folder's coder graph: a coder's output.
///
/// Coders pull from their inputs a buffer at a time (an existential call per buffer, never per byte).
protocol ByteStream: AnyObject {
    /// Appends the stream's next bytes to `output`: at least one while the stream has any and `output` has room.
    ///
    /// - Returns: `false` once the stream has nothing more (nothing was appended).
    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool
}

/// Where a coder reads its input: a pack stream in the mapped archive (all of it available at once, read in place),
/// or another coder's output, staged in a buffer.
///
/// Decoders that work a unit at a time (BytesCompression's: a unit is consumed only once all of it is there) get the
/// unconsumed bytes back with the next ones after them: the staging buffer is compacted before each fill, and is
/// larger than any decoder's unit (xz's 65,542 bytes the largest).
final class StreamInput {
    static let stagingCapacity = 256 << 10

    private var file: MappedFile?
    /// The pack stream's bytes still to read, in the mapping.
    private var mapped: Range<Int> = 0..<0
    private var upstream: any ByteStream?
    private var staging: RawStorage?
    private var start = 0
    private var end = 0
    private var upstreamDone = false

    init() {}

    /// Reads a pack stream from the mapped archive.
    func reset(file: MappedFile, range: Range<Int>) {
        self.file = file
        mapped = range
        upstream = nil
        start = 0
        end = 0
        upstreamDone = true
    }

    /// Reads another coder's output.
    func reset(upstream: any ByteStream) {
        file = nil
        mapped = 0..<0
        self.upstream = upstream
        if staging == nil { staging = RawStorage(byteCount: Self.stagingCapacity) }
        start = 0
        end = 0
        upstreamDone = false
    }

    /// Drops the references (the archive's mapping, other coders) between folders.
    func clear() {
        file = nil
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

    /// Brings more input: compacts what's unconsumed to the front of the staging buffer, then reads from the
    /// upstream coder until the buffer is full or it ends.
    ///
    /// - Returns: `false` if nothing more came (the input has ended).
    func fill() throws(SevenZipError) -> Bool {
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
