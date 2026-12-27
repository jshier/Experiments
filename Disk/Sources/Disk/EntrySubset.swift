/// Which of an archive's entries an extraction makes, in the format's own entry numbering: the type a format's
/// extraction options take beside their `disk` settings (`subset`, `nil` for every entry).
///
/// - `selected` entries are extracted as usual, at their paths.
/// - `sources` are unselected entries a selected one needs: the file a hard link or a file copy by path names. A format
///   writes each under a hidden name in the destination's probe directory (``Planner/hiddenFile(size:contents:metadata:storage:attachments:extendedAttributes:resourceForkSize:tag:)``)
///   and makes the links and copies from its token; the hidden name goes with the probe directory.
///
/// Everything else isn't checked, planned, or announced: a format skips it before Disk sees it, and stops decoding a
/// solid stream after ``lastNeeded``. Folders above a selected entry are made as the planner makes any missing folder.
/// The caller decides the subset (from the archive's catalog), closed over what selected entries need.
public struct EntrySubset: Sendable, Equatable {
    /// What an extraction does with one entry.
    public enum Membership: Sendable, Equatable {
        /// Extracted at its path.
        case selected
        /// Written hidden, for the links and copies of selected entries.
        case source
        /// Not extracted.
        case none
    }

    /// Two bits an entry, 32 entries a word: the low bit selected, the high bit a source.
    @export(implementation) let bits: [UInt64]
    /// The last selected or source entry, or -1 if there's none.
    public let lastNeeded: Int
    /// How many entries are selected.
    public let selectedCount: Int
    /// How many entries are sources (and not selected).
    public let sourceCount: Int

    /// A subset of `selected` entries and the `sources` they need. An index in both is selected; repeated indices count
    /// once.
    ///
    /// - Precondition: Every index is an entry number of the archive: at least 0, and less than its entry count (the
    ///   bitmap is sized by the largest index given, two bits an entry up to it).
    public init(selected: some Sequence<Int>, sources: some Sequence<Int> = [Int]()) {
        var bits: [UInt64] = []
        var last = -1
        var selectedCount = 0, sourceCount = 0
        func grow(_ index: Int) {
            precondition(index >= 0, "a negative entry index")
            let word = index >> 5
            if word >= bits.count { bits.append(contentsOf: repeatElement(0, count: max(word + 1 - bits.count, bits.count))) }
            last = max(last, index)
        }
        for index in selected {
            grow(index)
            let bit = UInt64(1) << UInt64((index & 31) << 1)
            if bits[index >> 5] & bit == 0 {
                bits[index >> 5] |= bit
                selectedCount += 1
            }
        }
        for index in sources {
            grow(index)
            let shift = UInt64((index & 31) << 1)
            if bits[index >> 5] >> shift & 3 == 0 {
                bits[index >> 5] |= 2 << shift
                sourceCount += 1
            }
        }
        self.bits = bits
        lastNeeded = last
        self.selectedCount = selectedCount
        self.sourceCount = sourceCount
    }

    /// No entry selected and none a source: nothing is extracted.
    @inlinable public var isEmpty: Bool { lastNeeded < 0 }

    /// What the extraction does with entry `index` (any index: one past the archive's entries is ``Membership/none``).
    @inlinable
    public func membership(of index: Int) -> Membership {
        guard index >= 0, index >> 5 < bits.count else { return .none }
        let pair = bits[index >> 5] >> UInt64((index & 31) << 1) & 3
        return pair & 1 != 0 ? .selected : pair != 0 ? .source : .none
    }

    /// Whether entry `index` is selected or a source.
    @inlinable
    public func isNeeded(_ index: Int) -> Bool {
        guard index >= 0, index >> 5 < bits.count else { return false }
        return bits[index >> 5] >> UInt64((index & 31) << 1) & 3 != 0
    }
}
