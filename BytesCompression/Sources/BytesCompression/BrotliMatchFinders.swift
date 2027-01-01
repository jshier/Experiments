internal import Bytes

// The match finders of quality 3 and up, and their one parse (Google's `CreateBackwardReferences`): the last
// distances first, then a bucket of a hash of 4 to 7 bytes, then, from quality 4 on, the static dictionary where nothing
// matched; lazy by up to four positions; Google's scores.
//
// Everything here reads the input with unchecked loads (`WordReads`). Their invariants, for a search at `position`:
// - `position + 8 <= dataEnd`, which is within the buffer: whole words at `position`. Later positions go through
//   `matchInTail`, which compares a byte at a time.
// - a candidate is `position - distance` with `1 <= distance <= maximumDistance`, which is at most the bytes before
//   `position` in the buffer: whatever a table's entry holds (an older stream's position, an empty slot's 0), it's
//   read only after that check, and its word ends before `position`'s does.
// - a match is at most `dataEnd - position` long.

/// A match a search found: `length` bytes from `distance` back, or a word of the static dictionary.
struct BrotliMatch {
    var length = 0
    /// Beyond every distance in the window for a dictionary word (RFC 7932, section 8).
    var distance = 0
    var score = BrotliMatch.minimumScore
    /// How many bytes longer the dictionary's word is than the match (its transform cuts them off); 0 for copies.
    var wordExcess = 0

    /// Google's `kMinScore`: a match has to beat it.
    static var minimumScore: Int { BrotliEngine.scoreBase &+ 100 }
}

/// A table of earlier positions by a hash of the bytes there. A value of addresses, so that the parse keeps them in
/// registers; valid while the table they're of lives.
protocol BrotliFinder {
    /// The last distances as its searches try them.
    associatedtype Probes

    /// Whether a position without a match is looked up in the static dictionary.
    static var looksUpWords: Bool { get }
    /// How much better a match has to score a position later to be taken instead.
    static var lazyGain: Int { get }
    /// How many of the last distances a search tries: the last alone, all 4, or Google's 10 or 16, with those next to the last two.
    var probeCount: Int { get }
    /// The entries of a bucket.
    var ways: Int { get }
    /// The fewest bytes its hash needs.
    var hashLength: Int { get }
    /// How long a parse goes without a match before it skips positions.
    var skipWindow: Int { get }

    /// The last distances to try, for positions from one on that `maximumDistance` bytes (at least 1) come before. Each is within that, or 1 in its
    /// place: they're only candidates, the command's code comes from the cache itself. Valid until the next call.
    func probes(_ cache: InlineArray<4, Int>, maximumDistance: Int) -> Probes
    /// The `index`th of them.
    func probe(_ probes: Probes, _ index: Int) -> Int
    /// Puts `absolute`, a position whose next 8 bytes are `word`, into its bucket.
    func insert(_ word: UInt64, _ absolute: UInt32)
    /// The `age`th entry (from 0) of `word`'s bucket.
    func entry(_ word: UInt64, _ age: Int) -> UInt32
    /// The best match at `position` (whose next 8 bytes are `word`), which goes into the table.
    ///
    /// - Parameters:
    ///   - absolute: `position` in the table's position space.
    ///   - floor: A length the table's matches have to exceed, where the finder takes one (at most `maximumLength`).
    func match(
        _ buffer: RawSpan, _ position: Int, word: UInt64, maximumLength: Int, maximumDistance: Int, absolute: UInt32, probes: Probes,
        floor: Int
    ) -> BrotliMatch
}

extension BrotliFinder {
    /// Google's `kHashMul64`, shifted so that a word's product depends on its first `hashLength` bytes only.
    static func multiplier(hashLength: Int) -> UInt64 {
        0x1FE3_5A7B_D357_9BD3 &<< UInt64(64 &- 8 &* hashLength)
    }

    /// The match from `position` to `candidate`, whose words differ by `difference`.
    @inline(__always)
    static func matchLength(_ buffer: RawSpan, _ position: Int, _ candidate: Int, _ difference: UInt64, maximumLength: Int) -> Int {
        difference != 0
            ? difference.trailingZeroBitCount &>> 3
            : DeflateCompressor.extend(buffer, position, candidate, from: 8, maxLength: maximumLength)
    }

    /// Takes the match from `position` to an entry of its bucket, `distance` back, if it's the best yet.
    @inline(__always)
    static func consider(
        _ buffer: RawSpan, _ position: Int, distance: Int, word: UInt64, maximumLength: Int, _ best: inout BrotliMatch, _ bestLength: inout Int
    ) {
        let candidate = position &- distance
        // Longer than the best only if it agrees through the byte that would make it longer.
        guard WordReads.load32(buffer, candidate &+ bestLength &- 3) == WordReads.load32(buffer, position &+ bestLength &- 3) else { return }
        let difference = WordReads.load64(buffer, candidate) ^ word
        guard UInt32(truncatingIfNeeded: difference) == 0 else { return }
        let length = matchLength(buffer, position, candidate, difference, maximumLength: maximumLength)
        let score = BrotliEngine.score(length: length, distance: distance)
        if score > best.score {
            best.length = length
            best.distance = distance
            best.score = score
            bestLength = length
        }
    }

    var skipWindow: Int { 64 }
}

// MARK: - Qualities 3 and 4

/// The table of qualities 3 and 4: buckets of 2 or 4 positions, an entry's slot the low bits of its position (Google's
/// `HashLongestMatchQuickly`), so an insertion is a hash and a store.
@safe
struct BrotliDirectTable: ~Copyable {
    private let memory: CodecWorkspace
    /// log2 of the entries.
    let bits: Int

    /// Zeroed: an empty slot's position reads as one before every stream's first.
    ///
    /// - Parameter bits: log2 of the entries; 0 for a placeholder, which has no finder.
    init(bits: Int) {
        self.bits = bits
        memory = CodecWorkspace(byteCount: 4 &<< bits)
    }

    /// Empties it: before the positions would wrap.
    mutating func clear() {
        // Unsafe: filling the allocation. Safe: `byteCount` is its size.
        unsafe memory.base.initializeMemory(as: UInt8.self, repeating: 0, count: memory.byteCount)
    }

    /// A finder on the first `1 << bits` entries.
    func finder<Ways: BrotliWays>(bits: Int, hashLength: Int, _: Ways.Type) -> BrotliDirectFinder<Ways> {
        precondition(bits >= 8 && bits <= self.bits && (4...8).contains(hashLength), "A placeholder of a Brotli table, or a hash not chosen")
        // Unsafe: a typed pointer to the allocation. Safe: it's aligned to 64 bytes, and holds the entries a hash of `bits` bits names.
        return unsafe BrotliDirectFinder(
            table: memory.pointer(0, as: UInt32.self), shift: UInt64(64 &- bits),
            multiplier: BrotliDirectFinder<Ways>.multiplier(hashLength: hashLength), hashLength: hashLength
        )
    }
}

/// A direct table's bucket size and what goes with it: constants, for a copy of the parse each.
protocol BrotliWays {
    static var count: Int { get }
    static var looksUpWords: Bool { get }
}

enum BrotliTwoWays: BrotliWays {
    static var count: Int { 2 }
    static var looksUpWords: Bool { false }
}

enum BrotliFourWays: BrotliWays {
    static var count: Int { 4 }
    static var looksUpWords: Bool { true }
}

@safe
struct BrotliDirectFinder<Ways: BrotliWays>: BrotliFinder {
    let table: UnsafeMutablePointer<UInt32>
    /// 64 less the table's bits: a hash's top bits are the entry.
    let shift: UInt64
    let multiplier: UInt64
    let hashLength: Int

    static var looksUpWords: Bool { Ways.looksUpWords }
    static var lazyGain: Int { 175 }
    var probeCount: Int { 1 }
    var ways: Int { Ways.count }

    @inline(__always)
    func probes(_ cache: InlineArray<4, Int>, maximumDistance: Int) -> Int { cache[0] <= maximumDistance ? cache[0] : 1 }
    @inline(__always)
    func probe(_ probes: Int, _: Int) -> Int { probes }

    /// The first entry of `word`'s bucket.
    @inline(__always)
    private func bucket(_ word: UInt64) -> Int {
        Int(truncatingIfNeeded: (word &* multiplier) &>> shift) & ~(Ways.count &- 1)
    }

    @inline(always)
    func insert(_ word: UInt64, _ absolute: UInt32) {
        // Unsafe: an unchecked store. Safe: a hash has the table's bits, and the slot is within its bucket, whose count
        // divides the table's.
        unsafe table[bucket(word) | Int(absolute) & (Ways.count &- 1)] = absolute
    }

    @inline(always)
    func entry(_ word: UInt64, _ age: Int) -> UInt32 {
        // Unsafe and safe as `insert`'s store.
        unsafe table[bucket(word) | age & (Ways.count &- 1)]
    }

    @inline(always)
    func match(
        _ buffer: RawSpan, _ position: Int, word: UInt64, maximumLength: Int, maximumDistance: Int, absolute: UInt32, probes: Int,
        floor: Int
    ) -> BrotliMatch {
        var best = BrotliMatch()
        var bestLength = max(floor, 3)
        let difference = WordReads.load64(buffer, position &- probes) ^ word
        if UInt32(truncatingIfNeeded: difference) == 0 {
            let length = Self.matchLength(buffer, position, position &- probes, difference, maximumLength: maximumLength)
            if length > bestLength {
                best.length = length
                best.distance = probes
                best.score = 135 &* length &+ BrotliEngine.scoreBase &+ 15
                bestLength = length
            }
        }
        let bucket = bucket(word)
        var way = 0
        while way < Ways.count && bestLength < maximumLength {
            // Unsafe and safe as `insert`'s store.
            let distance = unsafe Int(absolute &- table[bucket &+ way])
            way &+= 1
            guard UInt(bitPattern: distance &- 1) < UInt(bitPattern: maximumDistance) else { continue }
            Self.consider(buffer, position, distance: distance, word: word, maximumLength: maximumLength, &best, &bestLength)
        }
        // Unsafe and safe as `insert`'s store.
        unsafe table[bucket | Int(absolute) & (Ways.count &- 1)] = absolute
        return best
    }
}

// MARK: - Quality 5 and up

/// The table of quality 5 and up: buckets of 16 positions or more (a power of two), newest first from each bucket's head, with 8 more bits of their
/// hash each, compared 16 at a time (Google's SIMD hashers' idea).
@safe
struct BrotliTaggedTable: ~Copyable {
    /// log2 of the buckets; a stream may use fewer of them (`BrotliMatcher.Shape`).
    let bucketBits: Int
    let ways: Int
    private let memory: CodecWorkspace

    /// The deep finder's last distances, at the start: 16 of them.
    static var probesByteCount: Int { 16 &* MemoryLayout<Int>.stride }
    /// Where the heads, the tags, and then the positions start: a byte a bucket, the slot of its newest position; a byte and 4 bytes an entry.
    private var headsOffset: Int { Self.probesByteCount }
    private var tagsOffset: Int { headsOffset &+ max(1 &<< bucketBits, 64) }
    private var positionsOffset: Int { tagsOffset &+ ways &<< bucketBits }

    /// Zeroed: an empty slot's position reads as one before every stream's first.
    ///
    /// - Parameters:
    ///   - bucketBits: log2 of the buckets, 15 at most.
    ///   - ways: The entries of a bucket: 16 through 256, or 0 for a placeholder, which has no finder.
    init(bucketBits: Int, ways: Int) {
        precondition(bucketBits <= 15 && (ways == 0 || (16...256).contains(ways) && ways & (ways &- 1) == 0), "Not a Brotli table's shape")
        self.bucketBits = bucketBits
        self.ways = ways
        memory = CodecWorkspace(byteCount: ways == 0 ? 1 : Self.probesByteCount &+ max(1 &<< bucketBits, 64) &+ 5 &* ways &<< bucketBits)
    }

    /// Empties it: before the positions would wrap.
    mutating func clear() {
        // Unsafe: filling the allocation. Safe: `byteCount` is its size.
        unsafe memory.base.initializeMemory(as: UInt8.self, repeating: 0, count: memory.byteCount)
    }

    /// A finder on the first `1 << bits` buckets, of 16 entries.
    func finder(bits: Int, hashLength: Int) -> Finder {
        precondition(ways == 16 && bits <= bucketBits && (4...8).contains(hashLength), "A placeholder of a Brotli table, or a hash not chosen")
        // Unsafe: typed pointers into the allocation. Safe: the regions are inside it, the positions' offset a multiple of 4.
        return unsafe Finder(
            heads: memory.pointer(headsOffset, as: UInt8.self), tags: memory.pointer(tagsOffset), positions: memory.pointer(positionsOffset, as: UInt32.self),
            multiplier: Finder.multiplier(hashLength: hashLength), shift: UInt64(64 &- 8 &- bits), hashLength: hashLength
        )
    }

    /// A finder on the first `1 << bits` buckets, of any number of entries.
    func deepFinder(bits: Int, hashLength: Int, probeCount: Int, skipWindow: Int) -> DeepFinder {
        precondition(ways >= 32 && bits <= bucketBits && (4...8).contains(hashLength), "A placeholder of a Brotli table, or a hash not chosen")
        precondition((4...16).contains(probeCount), "Brotli has 16 codes for last distances")
        // Unsafe and safe as `finder`'s pointers; the last distances' 16 are at the start, aligned to 64 bytes.
        return unsafe DeepFinder(
            lastDistances: memory.pointer(0, as: Int.self), heads: memory.pointer(headsOffset, as: UInt8.self), tags: memory.pointer(tagsOffset),
            positions: memory.pointer(positionsOffset, as: UInt32.self), multiplier: DeepFinder.multiplier(hashLength: hashLength),
            shift: UInt64(64 &- 8 &- bits), hashLength: hashLength, ways: ways, probeCount: probeCount, skipWindow: skipWindow
        )
    }

    @safe
    struct Finder: BrotliFinder {
        let heads: UnsafeMutablePointer<UInt8>
        let tags: UnsafeMutableRawPointer
        let positions: UnsafeMutablePointer<UInt32>
        let multiplier: UInt64
        /// What leaves a hash's top bits: the bucket's, then 8 of the tag.
        let shift: UInt64
        let hashLength: Int

        static var looksUpWords: Bool { true }
        /// Google's is 175: 115 makes 20 files 0.2% smaller, in the same time.
        static var lazyGain: Int { 115 }
        var probeCount: Int { 4 }
        var ways: Int { Self.ways }
        private static var ways: Int { 16 }

        @inline(__always)
        func probes(_ cache: InlineArray<4, Int>, maximumDistance: Int) -> SIMD4<Int> {
            var probes = SIMD4<Int>()
            probes.x = cache[0] <= maximumDistance ? cache[0] : 1
            probes.y = cache[1] <= maximumDistance ? cache[1] : 1
            probes.z = cache[2] <= maximumDistance ? cache[2] : 1
            probes.w = cache[3] <= maximumDistance ? cache[3] : 1
            return probes
        }

        @inline(__always)
        func probe(_ probes: SIMD4<Int>, _ index: Int) -> Int { probes[index] }

        /// A word's bucket and, in the low 8 bits, its tag.
        @inline(__always)
        private func hash(_ word: UInt64) -> Int {
            Int(truncatingIfNeeded: (word &* multiplier) &>> shift)
        }

        /// Puts `absolute` into `hash`'s bucket, as its newest, with its tag.
        @inline(__always)
        private func insert(hash: Int, _ absolute: UInt32) {
            let bucket = hash &>> 8
            // Unsafe: unchecked accesses. Safe: a bucket is below the table's count (`shift` leaves its bits and the tag's), a slot below
            // `ways`, so each is inside its region of the table.
            let slot = unsafe (Int(heads[bucket]) &- 1) & (Self.ways &- 1)
            unsafe heads[bucket] = UInt8(truncatingIfNeeded: slot)
            let index = bucket &* Self.ways &+ slot
            unsafe tags.storeBytes(of: UInt8(truncatingIfNeeded: hash), toByteOffset: index, as: UInt8.self)
            unsafe positions[index] = absolute
        }

        @inline(always)
        func insert(_ word: UInt64, _ absolute: UInt32) {
            insert(hash: hash(word), absolute)
        }

        @inline(always)
        func entry(_ word: UInt64, _ age: Int) -> UInt32 {
            let bucket = hash(word) &>> 8
            // Unsafe and safe as `insert`'s accesses (a head is below `ways`).
            return unsafe positions[bucket &* Self.ways &+ (Int(heads[bucket]) &+ age) & (Self.ways &- 1)]
        }

        @inline(always)
        func match(
            _ buffer: RawSpan, _ position: Int, word: UInt64, maximumLength: Int, maximumDistance: Int, absolute: UInt32, probes: SIMD4<Int>,
            floor _: Int
        ) -> BrotliMatch {
            var best = BrotliMatch()
            // The bucket's matches have to be longer than this.
            var bestLength = 3
            let hash = hash(word)
            let bucket = hash &>> 8
            // The last distances, tested together: most searches match at none of them.
            let difference0 = WordReads.load64(buffer, position &- probes.x) ^ word
            let difference1 = WordReads.load64(buffer, position &- probes.y) ^ word
            let difference2 = WordReads.load64(buffer, position &- probes.z) ^ word
            let difference3 = WordReads.load64(buffer, position &- probes.w) ^ word
            if (difference0 &<< 48 == 0) || (difference1 &<< 48 == 0) || (difference2 &<< 40 == 0) || (difference3 &<< 40 == 0) {
                @inline(__always)
                func consider(_ difference: UInt64, _ distance: Int, ignoring shift: UInt64, penalty: Int) {
                    guard difference &<< shift == 0 else { return }
                    let length = Self.matchLength(buffer, position, position &- distance, difference, maximumLength: maximumLength)
                    let score = 135 &* length &+ BrotliEngine.scoreBase &+ 15 &- penalty
                    if score > best.score {
                        best.length = length
                        best.distance = distance
                        best.score = score
                    }
                }
                // Google's penalties (`BackwardReferencePenaltyUsingLastDistance`), and its shortest matches: 2 bytes at the
                // last two distances, 3 at the others.
                consider(difference0, probes.x, ignoring: 48, penalty: 0)
                consider(difference1, probes.y, ignoring: 48, penalty: 39)
                consider(difference2, probes.z, ignoring: 40, penalty: 43)
                consider(difference3, probes.w, ignoring: 40, penalty: 43)
                bestLength = max(best.length, 3)
            }
            // The bucket, newest first: a nibble for each slot whose tag matches, rotated so that the head's is the lowest.
            // Unsafe and safe as `insert`'s accesses; a bucket's tags are 16 bytes at a multiple of 16.
            let head = unsafe Int(heads[bucket])
            let group = unsafe tags.load(fromByteOffset: bucket &* Self.ways, as: SIMD16<UInt8>.self)
            var slots = ByteLanes(group ^ SIMD16(repeating: UInt8(truncatingIfNeeded: hash))).matching(0).nibbleMask
            slots = slots &>> UInt64(4 &* head) | slots &<< UInt64((64 &- 4 &* head) & 63)
            if bestLength < maximumLength {
                while slots != 0 {
                    let slot = (slots.trailingZeroBitCount &>> 2 &+ head) & (Self.ways &- 1)
                    slots &= slots &- 1
                    let distance = unsafe Int(absolute &- positions[bucket &* Self.ways &+ slot])
                    // Out of the window (or an older stream's, or empty): the rest are older still.
                    guard UInt(bitPattern: distance &- 1) < UInt(bitPattern: maximumDistance) else { break }
                    Self.consider(buffer, position, distance: distance, word: word, maximumLength: maximumLength, &best, &bestLength)
                    if bestLength >= maximumLength { break }
                }
            }
            insert(hash: hash, absolute)
            return best
        }
    }
}

extension BrotliTaggedTable {
    /// Quality 6 and up: `Finder`'s searches over 32 entries or more, 64 tags compared into one mask, and more of the distances near the last ones.
    @safe
    struct DeepFinder: BrotliFinder {
        let lastDistances: UnsafeMutablePointer<Int>
        let heads: UnsafeMutablePointer<UInt8>
        let tags: UnsafeMutableRawPointer
        let positions: UnsafeMutablePointer<UInt32>
        let multiplier: UInt64
        let shift: UInt64
        let hashLength: Int
        let ways: Int
        let probeCount: Int
        let skipWindow: Int

        static var looksUpWords: Bool { true }
        static var lazyGain: Int { 115 }

        /// Google's `PrepareDistanceCache`: the last four, then the last one's neighbours 1 to 3 away, then the one's before it. They stay in
        /// the table's memory, which a search reads them from.
        @inline(__always)
        func probes(_ cache: InlineArray<4, Int>, maximumDistance: Int) {
            // Unsafe: unchecked stores. Safe: 16 distances at most, `probesByteCount`.
            @inline(__always)
            func set(_ index: Int, _ distance: Int) {
                unsafe lastDistances[index] = distance >= 1 && distance <= maximumDistance ? distance : 1
            }
            for index in 0..<4 {
                set(index, cache[index])
            }
            for (start, last) in [(4, cache[0]), (10, cache[1])] as InlineArray<2, (Int, Int)> where probeCount > start {
                for step in 1...3 {
                    set(start &+ 2 &* step &- 2, last &- step)
                    set(start &+ 2 &* step &- 1, last &+ step)
                }
            }
        }

        @inline(__always)
        func probe(_: Void, _ index: Int) -> Int { unsafe lastDistances[index & 15] }

        @inline(__always)
        private func hash(_ word: UInt64) -> Int {
            Int(truncatingIfNeeded: (word &* multiplier) &>> shift)
        }

        @inline(always)
        func insert(_ word: UInt64, _ absolute: UInt32) {
            let hash = hash(word)
            let bucket = hash &>> 8
            // Unsafe and safe as `Finder`'s `insert`.
            let slot = unsafe (Int(heads[bucket]) &- 1) & (ways &- 1)
            unsafe heads[bucket] = UInt8(truncatingIfNeeded: slot)
            let index = bucket &* ways &+ slot
            unsafe tags.storeBytes(of: UInt8(truncatingIfNeeded: hash), toByteOffset: index, as: UInt8.self)
            unsafe positions[index] = absolute
        }

        @inline(always)
        func entry(_ word: UInt64, _ age: Int) -> UInt32 {
            let bucket = hash(word) &>> 8
            // Unsafe and safe as `insert`'s accesses (a head is below `ways`).
            return unsafe positions[bucket &* ways &+ (Int(heads[bucket]) &+ age) & (ways &- 1)]
        }

        @inline(always)
        func match(
            _ buffer: RawSpan, _ position: Int, word: UInt64, maximumLength: Int, maximumDistance: Int, absolute: UInt32, probes _: Void,
            floor _: Int
        ) -> BrotliMatch {
            var best = BrotliMatch()
            var index = 0
            while index < probeCount {
                // Unsafe: an unchecked read. Safe: `probes` set `probeCount` of them.
                let distance = unsafe lastDistances[index]
                let difference = WordReads.load64(buffer, position &- distance) ^ word
                let code = index
                index &+= 1
                // 3 bytes, or 2 at the last two distances.
                guard difference &<< (code < 2 ? 48 : 40) == 0 else { continue }
                let length = Self.matchLength(buffer, position, position &- distance, difference, maximumLength: maximumLength)
                let score = BrotliEngine.lastDistanceScore(length: length, cacheIndex: code)
                if score > best.score {
                    best.length = length
                    best.distance = distance
                    best.score = score
                }
            }
            var bestLength = max(best.length, 3)
            let hash = hash(word)
            let bucket = hash &>> 8
            if bestLength < maximumLength {
                search(buffer, position, hash: hash, word: word, maximumLength: maximumLength, maximumDistance: maximumDistance, absolute: absolute, &best, &bestLength)
            }
            // Unsafe and safe as `insert`'s accesses.
            let slot = unsafe (Int(heads[bucket]) &- 1) & (ways &- 1)
            unsafe heads[bucket] = UInt8(truncatingIfNeeded: slot)
            unsafe tags.storeBytes(of: UInt8(truncatingIfNeeded: hash), toByteOffset: bucket &* ways &+ slot, as: UInt8.self)
            unsafe positions[bucket &* ways &+ slot] = absolute
            return best
        }

        /// The bucket, newest first. One mask of 64 tags and one loop over its bits (a loop for each 16 mispredicted at every group's end: a third more
        /// cycles on text): of 32 entries the mask holds each twice, so that it's shifted to the head where one of 64 is rotated; larger buckets start at the head's
        /// 64, and end with those of them before it.
        @inline(__always)
        private func search(
            _ buffer: RawSpan, _ position: Int, hash: Int, word: UInt64, maximumLength: Int, maximumDistance: Int, absolute: UInt32,
            _ best: inout BrotliMatch, _ bestLength: inout Int
        ) {
            let first = (hash &>> 8) &* ways
            // Unsafe and safe as `insert`'s accesses; groups of tags are 16 bytes at multiples of 16 within the bucket.
            let head = unsafe Int(heads[hash &>> 8])
            let tag = SIMD16(repeating: UInt8(truncatingIfNeeded: hash))
            @inline(__always)
            func matches(_ group: Int) -> ByteMatches {
                ByteLanes(unsafe tags.load(fromByteOffset: first &+ group, as: SIMD16<UInt8>.self) ^ tag).matching(0)
            }
            if ways <= 64 {
                let second = ways &- 32
                var slots = ByteBlock.gather(matches(0), matches(16), matches(second), matches(second &+ 16))
                let shift = UInt64(head)
                slots = ways == 32 ? slots &>> shift & 0xFFFF_FFFF : slots &>> shift | slots &<< ((64 &- shift) & 63)
                while slots != 0 {
                    let slot = (slots.trailingZeroBitCount &+ head) & (ways &- 1)
                    slots &= slots &- 1
                    let distance = unsafe Int(absolute &- positions[first &+ slot])
                    // Out of the window (or an older stream's, or empty): the rest are older still.
                    guard UInt(bitPattern: distance &- 1) < UInt(bitPattern: maximumDistance) else { return }
                    Self.consider(buffer, position, distance: distance, word: word, maximumLength: maximumLength, &best, &bestLength)
                    if bestLength >= maximumLength { return }
                }
                return
            }
            let split = UInt64.max &<< UInt64(head & 63)
            var mask = split
            var block = head & ~63
            var left = ways
            while true {
                var slots = ByteBlock.gather(matches(block), matches(block &+ 16), matches(block &+ 32), matches(block &+ 48)) & mask
                while slots != 0 {
                    let slot = block &+ slots.trailingZeroBitCount
                    slots &= slots &- 1
                    let distance = unsafe Int(absolute &- positions[first &+ slot])
                    guard UInt(bitPattern: distance &- 1) < UInt(bitPattern: maximumDistance) else { return }
                    Self.consider(buffer, position, distance: distance, word: word, maximumLength: maximumLength, &best, &bestLength)
                    if bestLength >= maximumLength { return }
                }
                if left <= 0 { return }
                left &-= 64
                block = (block &+ 64) & (ways &- 1)
                mask = left == 0 ? ~split : .max
            }
        }
    }
}

// MARK: - The parse

extension BrotliMatcher {
    /// The parse of quality 6 and up.
    @inline(never)
    mutating func parseDeep(
        _ buffer: RawSpan, from start: Int, to end: Int, dataEnd: Int, origin: Int, _ commands: inout MutableSpan<BrotliCommand>,
        _ table: borrowing BrotliTaggedTable
    ) -> (end: Int, commandCount: Int) {
        let finder = table.deepFinder(
            bits: shape.bits, hashLength: shape.hashLength, probeCount: quality == 6 ? 4 : quality < 9 ? 10 : 16, skipWindow: quality < 9 ? 64 : 512
        )
        return parse(buffer, from: start, to: end, dataEnd: dataEnd, origin: origin, &commands, finder)
    }

    /// The parse of quality 5.
    @inline(never)
    mutating func parseTagged(
        _ buffer: RawSpan, from start: Int, to end: Int, dataEnd: Int, origin: Int, _ commands: inout MutableSpan<BrotliCommand>,
        _ table: borrowing BrotliTaggedTable
    ) -> (end: Int, commandCount: Int) {
        parse(buffer, from: start, to: end, dataEnd: dataEnd, origin: origin, &commands, table.finder(bits: shape.bits, hashLength: shape.hashLength))
    }

    /// The parse of quality 4.
    @inline(never)
    mutating func parseFourWays(
        _ buffer: RawSpan, from start: Int, to end: Int, dataEnd: Int, origin: Int, _ commands: inout MutableSpan<BrotliCommand>,
        _ table: borrowing BrotliDirectTable
    ) -> (end: Int, commandCount: Int) {
        parse(buffer, from: start, to: end, dataEnd: dataEnd, origin: origin, &commands, table.finder(bits: shape.bits, hashLength: shape.hashLength, BrotliFourWays.self))
    }

    /// The parse of quality 3.
    @inline(never)
    mutating func parseTwoWays(
        _ buffer: RawSpan, from start: Int, to end: Int, dataEnd: Int, origin: Int, _ commands: inout MutableSpan<BrotliCommand>,
        _ table: borrowing BrotliDirectTable
    ) -> (end: Int, commandCount: Int) {
        parse(buffer, from: start, to: end, dataEnd: dataEnd, origin: origin, &commands, table.finder(bits: shape.bits, hashLength: shape.hashLength, BrotliTwoWays.self))
    }

    /// A finder's `match` for the last 7 positions of the data, where a whole word would run past it: compares a byte at a
    /// time, and inserts nothing (the next call's parse does, once the data goes on).
    @inline(never)
    private static func matchInTail<Finder: BrotliFinder>(
        _ buffer: RawSpan, _ position: Int, dataEnd: Int, maximumDistance: Int, absolute: UInt32, probes: Finder.Probes, _ finder: Finder
    ) -> BrotliMatch {
        var best = BrotliMatch()
        let maximumLength = dataEnd &- position
        for index in 0..<finder.probeCount {
            let distance = finder.probe(probes, index)
            let length = DeflateCompressor.extend(buffer, position, position &- distance, from: 0, maxLength: maximumLength)
            guard length >= (finder.probeCount == 1 ? 4 : index < 2 ? 2 : 3) else { continue }
            let score = BrotliEngine.lastDistanceScore(length: length, cacheIndex: index)
            if score > best.score { best = BrotliMatch(length: length, distance: distance, score: score) }
        }
        guard maximumLength >= finder.hashLength else { return best }
        var word: UInt64 = 0
        for index in 0..<maximumLength {
            word |= UInt64(WordReads.byte(buffer, position &+ index)) &<< UInt64(8 &* index)
        }
        for age in 0..<finder.ways {
            let distance = Int(absolute &- finder.entry(word, age))
            guard UInt(bitPattern: distance &- 1) < UInt(bitPattern: maximumDistance) else { continue }
            let length = DeflateCompressor.extend(buffer, position, position &- distance, from: 0, maxLength: maximumLength)
            guard length >= 4 else { continue }
            let score = BrotliEngine.score(length: length, distance: distance)
            if score > best.score { best = BrotliMatch(length: length, distance: distance, score: score) }
        }
        return best
    }

    /// Inserts `buffer[start..<end]`'s positions without searching, those with a whole word before `dataEnd`.
    @inline(__always)
    func prime<Finder: BrotliFinder>(_ buffer: RawSpan, from start: Int, to end: Int, dataEnd: Int, origin: Int, _ finder: Finder) {
        let bias = streamBase &+ UInt32(truncatingIfNeeded: origin) &+ 1
        var position = start
        let stop = min(end, dataEnd &- 7)
        while position < stop {
            finder.insert(WordReads.load64(buffer, position), bias &+ UInt32(truncatingIfNeeded: position))
            position &+= 1
        }
    }

    /// Parses `buffer[start..<end]` into commands, as the other qualities' `parse`, with `finder`: a copy of it for each. Ends early if the
    /// command store fills (the next meta-block goes on from there).
    ///
    /// - Returns: Where parsing ended, and the number of commands, the last one literals only.
    @inline(__always)
    private mutating func parse<Finder: BrotliFinder>(
        _ buffer: RawSpan, from start: Int, to end: Int, dataEnd: Int, origin: Int, _ commands: inout MutableSpan<BrotliCommand>, _ finder: Finder
    ) -> (end: Int, commandCount: Int) {
        let windowSize = windowSize
        let bias = streamBase &+ UInt32(truncatingIfNeeded: origin) &+ 1
        // The last position with a whole word before the data's end.
        let wordEnd = dataEnd &- 8
        // The positions before this call's that had no whole word after them then.
        let missed = insertedEnd &- origin
        if missed >= 0 && missed < start {
            prime(buffer, from: missed, to: start, dataEnd: dataEnd, origin: origin, finder)
        }
        var cache = distanceCache
        var position = start
        var insert = 0
        var count = 0
        let limit = BrotliEngine.maximumSplitCommands &- 1
        if origin &+ position == 0 && position < end {
            // Nothing before the stream's first byte to match.
            if position <= wordEnd { finder.insert(WordReads.load64(buffer, position), bias &+ UInt32(truncatingIfNeeded: position)) }
            position &+= 1
            insert = 1
        }
        var probes = finder.probes(cache, maximumDistance: max(min(origin &+ position, windowSize), 1))
        var lookups = dictionaryLookups
        var words = dictionaryMatches
        let dictionary = Finder.looksUpWords ? BrotliDictionaryIndex.shared : BrotliDictionaryIndex.none
        let skipWindow = finder.skipWindow
        var skipFrom = position &+ skipWindow

        @inline(always)
        func search(_ position: Int, _ maximumDistance: Int, floor: Int) -> BrotliMatch {
            let absolute = bias &+ UInt32(truncatingIfNeeded: position)
            guard position <= wordEnd else {
                return Self.matchInTail(
                    buffer, position, dataEnd: dataEnd, maximumDistance: maximumDistance, absolute: absolute, probes: probes, finder
                )
            }
            let word = WordReads.load64(buffer, position)
            let maximumLength = min(dataEnd &- position, Self.maximumCopy)
            let match = finder.match(
                buffer, position, word: word, maximumLength: maximumLength, maximumDistance: maximumDistance, absolute: absolute, probes: probes,
                floor: min(floor, maximumLength)
            )
            // No match: a word of the static dictionary, while one lookup in 128 finds one (Google's rule).
            guard Finder.looksUpWords && match.length == 0 && words >= lookups &>> 7 else { return match }
            lookups &+= 2
            let head = UInt32(truncatingIfNeeded: word)
            let entries = dictionary.entries(head)
            guard entries != 0 else { return match }
            let found = BrotliDictionaryIndex.match(buffer, position, head: head, entries: entries, dataEnd: dataEnd, maximumDistance: maximumDistance)
            words &+= found.length > 0 ? 1 : 0
            return found
        }

        while position &+ 4 <= end && count < limit {
            var maximumDistance = min(origin &+ position, windowSize)
            var match = search(position, maximumDistance, floor: 0)
            guard match.length > 0 else {
                insert &+= 1
                position &+= 1
                // Long without a match: skip ahead, hashing less often (incompressible data).
                if position > skipFrom {
                    // (Google's steps, and twice the longest past 2 KB, where such data hardly changes.)
                    let passed = position &- skipFrom
                    let step = passed > 2048 ? 8 : passed > 4 &* skipWindow ? 4 : 2
                    let jump = min(position &+ step &* 4, min(end &- 4, wordEnd))
                    while position < jump {
                        finder.insert(WordReads.load64(buffer, position), bias &+ UInt32(truncatingIfNeeded: position))
                        insert &+= step
                        position &+= step
                    }
                }
                continue
            }
            // Look one position ahead (up to four times) for a clearly better match.
            var delayed = 0
            while position &+ 5 <= end && delayed < 4 {
                let nextDistance = min(origin &+ position &+ 1, windowSize)
                let next = search(position &+ 1, nextDistance, floor: match.length &- 1)
                guard next.score >= match.score &+ Finder.lazyGain else { break }
                position &+= 1
                insert &+= 1
                match = next
                maximumDistance = nextDistance
                delayed &+= 1
            }
            let code = Self.distanceCode(match.distance, cache)
            // (The decoder doesn't count a dictionary word's distance among the last ones.)
            if code != 0 && match.distance <= maximumDistance {
                cache[3] = cache[2]
                cache[2] = cache[1]
                cache[1] = cache[0]
                cache[0] = match.distance
            }
            probes = finder.probes(cache, maximumDistance: maximumDistance)
            var command = Self.command(insert: insert, copy: match.length &+ match.wordExcess, distanceCode: code)
            command.copy = UInt32(truncatingIfNeeded: match.length)
            command.wordExcess = UInt16(truncatingIfNeeded: match.wordExcess)
            commands[count] = command
            count &+= 1
            // Insert the copy's positions (the search inserted the first, and looking ahead the second); a run's (a distance
            // much shorter than the copy) only at its end, where they'd fill their bucket with the same bytes.
            let copyEnd = position &+ match.length
            let insertionEnd = min(copyEnd, wordEnd &+ 1)
            var next = position &+ 2
            if match.distance < match.length &>> 2 {
                next = max(next, copyEnd &- match.distance &* 4)
            }
            while next < insertionEnd {
                finder.insert(WordReads.load64(buffer, next), bias &+ UInt32(truncatingIfNeeded: next))
                next &+= 1
            }
            position = copyEnd
            insert = 0
            skipFrom = position &+ 2 &* match.length &+ skipWindow
        }
        if position < end && count < limit {
            insert &+= end &- position
            position = end
        }
        distanceCache = cache
        dictionaryLookups = lookups
        dictionaryMatches = words
        insertedEnd = origin &+ min(position, max(wordEnd &+ 1, 0))
        commands[count] = BrotliCommand(insert: UInt32(insert), copy: 0, distanceCode: 0, symbol: 0)
        return (position, count &+ 1)
    }
}

/// The static dictionary's words by their first four bytes, for the encoder: Google's `BuildDictionaryHashTable`.
@safe
struct BrotliDictionaryIndex: @unchecked Sendable {
    /// Two entries a hash of 14 bits: a word of 8 bytes or more, then a shorter one. An entry is the word's length in the
    /// high 5 bits and its index among the words of that length in the low 11; 0 for none.
    private let table: UnsafePointer<UInt32>

    /// The one index, made when a quality that looks words up first parses, and never freed or changed: `Sendable`.
    static let shared = BrotliDictionaryIndex()

    /// For finders that don't look words up: no table, and never asked.
    static var none: BrotliDictionaryIndex { unsafe BrotliDictionaryIndex(table: UnsafePointer(bitPattern: 64)!) }

    private init(table: UnsafePointer<UInt32>) { unsafe self.table = table }

    private init() {
        // Unsafe: an allocation of 2^14 pairs of entries. Safe: zeroed here, filled below at hashes of 14 bits, and owned by the process.
        let table = UnsafeMutablePointer<UInt32>.allocate(capacity: 1 << 14)
        unsafe table.initialize(repeating: 0, count: 1 << 14)
        let words = brotliDictionaryWords
        let bytes = words.span.bytes
        // Shorter words replace longer ones, and earlier ones later ones of their length.
        var length = 24
        while length >= 4 {
            let shift: UInt32 = length < 8 ? 16 : 0
            var index = (1 << Int(Brotli.dictionarySizeBits[length])) - 1
            while index >= 0 {
                let key = LZHash.hash(WordReads.load32(bytes, Int(Brotli.dictionaryOffsets[length]) + length * index), bits: 14)
                unsafe table[key] = table[key] & ~(0xFFFF << shift) | UInt32(length << 11 | index) << shift
                index -= 1
            }
            length -= 1
        }
        unsafe self.table = UnsafePointer(table)
    }

    /// Both entries for a word starting with `head`, the longer word's in the low half; 0 for none.
    @inline(__always)
    func entries(_ head: UInt32) -> UInt32 {
        // Unsafe: an unchecked read. Safe: the hash has 14 bits, the table's.
        unsafe table[LZHash.hash(head, bits: 14)]
    }

    /// Google's `kCutoffTransforms`: the transform that leaves off a word's last 0 through 9 bytes, less 4 times that many,
    /// 6 bits each.
    private static var cutoffTransforms: UInt64 { 0x071B_520A_DA2D_3200 }

    /// The better of two `entries`' words at `position`, whose first four bytes are `head`: whole, or without its last 1 to 9
    /// bytes, at least 4 left. At least 8 bytes of data follow `position`.
    @inline(never)
    static func match(_ buffer: RawSpan, _ position: Int, head: UInt32, entries: UInt32, dataEnd: Int, maximumDistance: Int) -> BrotliMatch {
        var best = BrotliMatch()
        let words = brotliDictionaryWords
        let bytes = words.span.bytes
        for slot in 0..<2 {
            let entry = Int(entries &>> UInt32(16 &* slot)) & 0xFFFF
            let length = entry &>> 11
            guard entry != 0 && length <= dataEnd &- position else { continue }
            let index = entry & 0x7FF
            let offset = Int(Brotli.dictionaryOffsets[length]) &+ length &* index
            // (Within the dictionary: entries are its words, of 4 bytes or more.)
            guard WordReads.load32(bytes, offset) == head else { continue }
            var matched = 4
            while matched < length && bytes.byte(at: offset &+ matched) == WordReads.byte(buffer, position &+ matched) {
                matched &+= 1
            }
            let cut = length &- matched
            guard cut < 10 else { continue }
            let transform = cut &<< 2 &+ Int(cutoffTransforms &>> UInt64(6 &* cut) & 0x3F)
            let distance = maximumDistance &+ 1 &+ index &+ transform &<< Int(Brotli.dictionarySizeBits[length])
            let score = BrotliEngine.score(length: matched, distance: distance)
            if score > best.score {
                best = BrotliMatch(length: matched, distance: distance, score: score, wordExcess: cut)
            }
        }
        return best
    }
}
