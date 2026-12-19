// What every archive format's contents reads share: the consumer's answer after each call, the result of an entry's
// check, and the window a range makes of an entry's decoded bytes. Each format package's read loop uses these, and the
// archive layer (NativeArchives) adapts them to its sinks.

/// What a reader of an archive's entries does after giving a consumer an entry's start, a piece of its contents, or
/// its end.
public enum ContentFlow: Sendable, Hashable {
    /// Go on: read this entry (given its start), give the next piece, take the next entry.
    case `continue`
    /// Skip the rest of this entry (no more of its pieces, then its end); the read goes on with the next.
    case skipEntry
    /// End the read: it returns normally, having stopped early.
    case stop
}

/// Whether an entry's bytes were checked, as a format's read reports it at the entry's end.
public enum ContentCheck<Failure: Error & Sendable>: Sendable {
    /// Its CRC, checksum, or MAC matched.
    case checked
    /// The format (or this entry) has no check.
    case noChecksum
    /// Decoding stopped before the entry's end (a range), so its check couldn't run.
    case partialRange
    /// The consumer skipped the rest of the entry.
    case skipped
    /// Checking was turned off.
    case disabled
    /// The entry has no contents (a directory, a link, a special file).
    case noContents
    /// The entry's own check failed (its CRC, checksum, size): the bytes given are wrong.
    case failed(Failure)
}

/// A range's window on one entry's decoded bytes: given each decoded chunk in order, gives the consumer the part
/// inside the range, and says when decoding can stop.
///
/// ```swift
/// var window = ContentWindow(range: request.range, size: entry.size)
/// // in the decoding loop:
/// switch window.give(chunk, to: piece) {
/// case .continue: break
/// case .rangeEnd: return .partialRange   // stop decoding: nothing more is wanted
/// case .skipEntry: …
/// case .stop: …
/// }
/// ```
public struct ContentWindow: Sendable {
    /// What the decoding loop does after a chunk.
    public enum Outcome: Sendable, Hashable {
        /// Decode the next chunk.
        case `continue`
        /// The range is complete and the entry isn't: stop decoding (its check can't run).
        case rangeEnd
        /// The consumer skipped the rest of the entry.
        case skipEntry
        /// The consumer ended the read.
        case stop
    }

    /// The bytes wanted, clamped to the entry when its size is known.
    public let range: Range<Int>
    /// The entry's size, if known (a range reaching it ends with the entry, so its check still runs).
    public let size: Int?
    @export(implementation) var decodedCount = 0
    @export(implementation) var givenCount = 0

    /// Decoded bytes so far.
    @inlinable public var decoded: Int { decodedCount }
    /// Bytes given to the consumer so far.
    @inlinable public var given: Int { givenCount }

    /// A window of `range` (`nil`: all) on an entry of `size` bytes (`nil`: unknown).
    @inlinable
    public init(range: Range<Int>?, size: Int?) {
        let wanted = range ?? 0..<Int.max
        self.range = size.map { wanted.clamped(to: 0..<Swift.max($0, wanted.lowerBound)) } ?? wanted
        self.size = size
    }

    /// Whether decoding is needed at all: false for an empty range (nothing to give; the entry's start and end are
    /// still given).
    @inlinable
    public var wantsBytes: Bool { !range.isEmpty }

    /// Where decoding may start, for a format that can seek within an entry (a stored entry, a block-indexed stream):
    /// the range's start. Call ``skip(to:)`` after seeking.
    @inlinable
    public var firstWantedOffset: Int { range.lowerBound }

    /// Records that decoding starts at `offset` (a format that sought within the entry), not at 0.
    @inlinable
    public mutating func skip(to offset: Int) {
        precondition(offset >= decodedCount && offset <= range.lowerBound, "a skip goes forward, at most to the range's start")
        decodedCount = offset
    }

    /// Gives the part of `chunk` (the next decoded bytes) inside the range to `piece`, and says what decoding does
    /// next.
    @inlinable @inline(__always)
    public mutating func give(_ chunk: RawSpan, to piece: (RawSpan) -> ContentFlow) -> Outcome {
        let start = decodedCount
        let decoded = start &+ chunk.byteCount
        decodedCount = decoded
        let lower = Swift.max(range.lowerBound, start), upper = Swift.min(range.upperBound, decoded)
        if lower < upper {
            let part = lower == start && upper == decoded ? chunk : chunk.extracting((lower &- start)..<(upper &- start))
            givenCount &+= part.byteCount
            switch piece(part) {
            case .continue: break
            case .skipEntry: return .skipEntry
            case .stop: return .stop
            }
        }
        if decoded >= range.upperBound, size.map({ decoded < $0 }) ?? true { return .rangeEnd }
        return .continue
    }
}

public extension ContentCheck {
    /// The check of an entry decoded to its end: `.disabled` when not verifying, `.noChecksum` when there's nothing to
    /// check (`matched` is `nil`), else `.checked` or `.failed(failure())`.
    @inlinable
    static func wholeEntry(verifies: Bool, matched: Bool?, failure: () -> Failure) -> ContentCheck {
        guard verifies else { return .disabled }
        guard let matched else { return .noChecksum }
        return matched ? .checked : .failed(failure())
    }

    /// The check for how an entry's decoding ended (``ContentWindow/Outcome``): `.partialRange` at a range's end,
    /// `.skipped` when the consumer skipped it, `whole()` when it was decoded to its end, and `nil` when the consumer
    /// stopped the read (no end is given).
    @inlinable
    static func ending(_ outcome: ContentWindow.Outcome, whole: () -> ContentCheck) -> ContentCheck? {
        switch outcome {
        case .continue: whole()
        case .rangeEnd: .partialRange
        case .skipEntry: .skipped
        case .stop: nil
        }
    }
}

public extension ContentFlow {
    /// Gives an entry with no bytes to read (a directory, a link, an empty file): its start, then its end with
    /// `check` (`.skipped` if the start was answered `.skipEntry`).
    ///
    /// - Returns: `true` if the consumer stopped the read.
    @inlinable
    static func giveEntryWithoutBytes<Failure>(
        begin: () -> ContentFlow, check: () -> ContentCheck<Failure>, end: (ContentCheck<Failure>) -> ContentFlow
    ) -> Bool {
        switch begin() {
        case .stop: true
        case .skipEntry: end(.skipped) == .stop
        case .continue: end(check()) == .stop
        }
    }
}
