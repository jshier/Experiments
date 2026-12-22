import Synchronization

/// The stretches of a file its readers have asked the kernel to read ahead (``MappedFile/readAhead(at:within:)``), and the
/// rule for the next: a reader entering a stretch needs it and the one after, and asks for ``batch`` more when either isn't there.
///
/// The file is cut into stretches by position, so readers anywhere in it agree on them, and what one asked for no other asks
/// for again. A small table remembers the latest; two that share a slot (half a gigabyte apart) forget each other, which
/// costs a call that finds everything there (12 µs for 16 MiB), never a wait. What's asked for never runs more than 80 MiB past a
/// reader's stretch's start, however large the file: the page cache isn't the archive's to fill.
package struct AskedStretches: ~Copyable, Sendable {
    /// The least kept on its way is a stretch: with 8 MiB, a reader that writes what it reads caught up with the disk (146 MB stored:
    /// 60 ms against 37; 64 MiB did no better).
    package static var defaultStretch: Int { 16 << 20 }
    /// The stretches asked for at once, after the reader's: a call for each 64 MiB of archive.
    package static var batch: Int { 4 }
    /// The least left to read that's worth a call.
    package static var minimumRun: Int { 1 << 20 }

    /// Each stretch's number and the range it was asked for within, mixed: 0 for none yet.
    private let slots = InlineArray<32, Atomic<UInt64>> { _ in Atomic(0) }
    private let stretch: Int
    private let minimumRun: Int

    /// - Precondition: `stretch` is positive.
    package init(stretch: Int = Self.defaultStretch, minimumRun: Int = Self.minimumRun) {
        precondition(stretch > 0, "an empty stretch")
        self.stretch = stretch
        self.minimumRun = minimumRun
    }

    /// The step for a reader at `position` that reads within `range`: what to ask for (`nil`: nothing), and the position from
    /// which to step again.
    package func step(at position: Int, within range: Range<Int>) -> (ask: Range<Int>?, next: Int) {
        precondition(position >= range.lowerBound && position <= range.upperBound, "a reader outside its range")
        guard range.upperBound - position >= minimumRun else { return (nil, range.upperBound) }
        let index = position / stretch
        let end = min((index + 1) * stretch, range.upperBound)
        let needsThis = take(index, within: range)
        var last = index
        while last < index + Self.batch, (last + 1) * stretch < range.upperBound, take(last + 1, within: range) {
            last += 1
        }
        guard needsThis || last > index else { return (nil, end) }
        // Whole stretches, not from the reader on: with several readers, the first to come needn't be the first in the file.
        let from = needsThis ? max(index * stretch, range.lowerBound) : end
        return (from..<min((last + 1) * stretch, range.upperBound), end)
    }

    /// Whether stretch `index` wasn't asked for yet; it has been from here on.
    private func take(_ index: Int, within range: Range<Int>) -> Bool {
        // By the range's end too: a stretch asked for within one entry isn't there for the next. (Not its start, which moves
        // with a reader that names what's left.)
        let key = (UInt64(truncatingIfNeeded: range.upperBound) &* 0x9E37_79B9_7F4A_7C15) ^ UInt64(truncatingIfNeeded: index &+ 1)
        let slot = index & 31
        // Relaxed: a hint. Asking twice, or an answer a moment old, costs a call.
        if slots[slot].load(ordering: .relaxed) == key { return false }
        return slots[slot].exchange(key, ordering: .relaxed) != key
    }
}
