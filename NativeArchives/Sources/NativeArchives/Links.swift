import Bytes
import Disk
import Foundation

// Links inside an archive, resolved as the file system would resolve them once expanded: symbolic links in a path's
// components (inside the archive only), and hard links to the entry carrying their data.

/// Which entry claims each path, by the rule expanding follows (the plan's "Selection": names resolve as `expand`
/// would write them): the first entry of a path claims it, and its folders too, as folders only implied, where nothing
/// claimed them before. An entry beneath a path claimed by a symbolic link or by anything but a folder is shadowed: it
/// isn't written, claims nothing, and isn't given (a path naming it resolves through the earlier link instead, or fails
/// after a file). A later entry at a claimed path is a duplicate (a later symbolic link there is never followed), except
/// a folder's entry over a folder only implied so far, which takes its place.
///
/// Recorded in archive order, a claim depends only on earlier entries: a walk decides as it goes, from the entries it
/// has recorded, and a walk stopped early decides as a whole one would.
// Unchecked `Sendable` and `@safe`: the slots point into the immutable bytes of arenas `arenas` keeps alive.
@safe
struct PathClaims: @unchecked Sendable {
    enum Status: UInt8 {
        /// The entry claims its path.
        case claimant
        /// An earlier entry claimed its path.
        case duplicate
        /// It lies beneath an earlier symbolic link or non-folder.
        case shadowed
    }

    /// A path's claim: its entry (`-1` for a folder only implied by names under it), and whether it's a folder.
    struct Claim {
        var entry: Int
        var isFolder: Bool
    }

    /// The result of resolving a path against the claims.
    enum Resolution {
        /// An entry (never a symbolic link when the last component's are followed), and whether a link was followed.
        case entry(Int, followedLink: Bool)
        /// A folder only implied so far (a folder's entry may still claim it): the path resolved.
        case impliedFolder([UInt8])
        /// A path no entry has claimed (yet): the path resolved up to it, which a later entry would have to claim.
        case unclaimed([UInt8])
        /// Nothing, whatever comes later: a link too many, a path or target too long, an absolute target, `..` past
        /// the root, a component after something that isn't a folder.
        case failed
    }

    /// A claimed path: its bytes (in a recorded name's arena, or folded into ``foldArena``; an implied folder's are a
    /// prefix of the name implying it) and its claim. Kept in claim order in ``records``; the table points at them.
    /// 16 bytes: whether it's a folder is the top bit of the length's word.
    @safe
    struct Record {
        var base: UnsafeRawPointer
        private var countAndFolder: UInt32
        /// The claimant's index; -1 for an implied folder.
        var entry: Int32

        init(base: UnsafeRawPointer, count: Int, entry: Int, isFolder: Bool) {
            unsafe self.base = base
            countAndFolder = UInt32(truncatingIfNeeded: count) & 0x7FFF_FFFF | (isFolder ? 0x8000_0000 : 0)
            self.entry = Int32(truncatingIfNeeded: entry)
        }

        var count: Int { Int(countAndFolder & 0x7FFF_FFFF) }
        var isFolder: Bool { countAndFolder & 0x8000_0000 != 0 }
    }

    /// A table slot, 8 bytes: a claim's hash (``hash(_:)``) and its index in ``records`` plus one (0: empty, so zeroed
    /// memory is an empty table). The hash rejects most mismatches without reading the record.
    struct Slot {
        var hash: UInt32
        var record: UInt32
    }

    /// The table: a power of two, at most half full (linear probing's runs stay short, far below ``longestRun``).
    /// Growing re-places only these 8-byte slots, by their stored hashes; the records stay where they are.
    private var slots: [Slot] = []
    /// Every claim, in claim order.
    private var records: [Record] = []
    /// Whether names are hashed with Swift's per-process keyed `Hasher` rather than CRC-32: names are hostile input,
    /// and CRC-32 is linear (four bytes give any name any CRC), so a probe run longer than ``longestRun`` switches.
    private var keyed = false
    /// The longest probe run an insert accepts before the table is hashed again, keyed.
    static let longestRun = 128
    /// Whether names are hashed keyed (a probe run grew too long).
    var isKeyed: Bool { keyed }
    /// The arenas the slots' names are in (a catalog's one, nearly always), kept alive with them.
    private var arenas: [NameArena] = []
    /// The last recorded name's arena (one of ``arenas``).
    private var lastArena: ObjectIdentifier?
    /// Where names that aren't in their normalization-folded form (NFD) are folded to: a path's NFC and NFD forms are
    /// one claim, as on a Mac volume. ASCII names, nearly all, are their own form.
    private var foldArena: NameArena?
    /// The entries shadowed (usually none: no allocation).
    private var shadowed: Set<Int> = []
    /// Entries recorded.
    private var recorded = 0
    /// A folder known claimed as one: the last entry's parent, or the last entry if a folder (archives list a folder's
    /// entries together, so most entries' parents are this, checked with one compare instead of a lookup).
    private var knownFolder: UnsafeRawBufferPointer?
    /// Whether ``record(_:kind:)`` lists the paths it claims in ``recentClaims``.
    var collectsClaims = false
    /// The paths claimed since the caller last emptied this (with ``collectsClaims``).
    var recentClaims: [ArchivePath] = []

    init() {}

    /// The claims of every entry of `catalog`.
    init(_ catalog: ArchiveCatalog) {
        // Slots for a folder only implied per entry too (8 bytes each, 4 × entries at half load), so the table
        // doesn't grow; the records grow ×2 by themselves if folders outnumber that.
        reserve(catalog.count * 2)
        records.reserveCapacity(catalog.count)
        for position in catalog.indices {
            record(catalog.path(at: position), kind: catalog.kinds[position])
        }
    }

    /// Room for `count` names without growing.
    private mutating func reserve(_ count: Int) {
        var capacity = 16
        while capacity < count * 2 {
            capacity <<= 1
        }
        guard capacity > slots.count else { return }
        rebuild(capacity: capacity)
    }

    /// The table at `capacity`: every slot placed again by its stored hash, or, when ``keyed``, every record hashed
    /// again (keyed).
    private mutating func rebuild(capacity: Int) {
        let old = slots
        // Zeroed with one `memset` (`repeating:` stores slot by slot): all-zero bytes are an empty slot.
        slots = unsafe [Slot](unsafeUninitializedCapacity: capacity) { buffer, initialized in
            // Unsafe: the new array's `capacity` slots, zeroed before they're counted initialized.
            _ = unsafe memset(buffer.baseAddress!, 0, capacity * MemoryLayout<Slot>.stride)
            initialized = capacity
        }
        if keyed {
            for index in records.indices {
                // Unsafe: a record's bytes, in a kept arena.
                let hash = unsafe Self.keyedHash(UnsafeRawBufferPointer(start: records[index].base, count: records[index].count))
                slots[emptySlot(crc: hash)] = Slot(hash: hash, record: UInt32(truncatingIfNeeded: index + 1))
            }
        } else {
            for slot in old where slot.record != 0 {
                slots[emptySlot(crc: slot.hash)] = slot
            }
        }
    }

    /// A name's hash: CRC-32, or keyed once a probe run was too long.
    @inline(__always)
    private func hash(_ buffer: UnsafeRawBufferPointer) -> UInt32 {
        unsafe keyed ? Self.keyedHash(buffer) : SelectorTable.hash(buffer)
    }

    /// `buffer` hashed by Swift's `Hasher` (seeded per process).
    private static func keyedHash(_ buffer: UnsafeRawBufferPointer) -> UInt32 {
        var hasher = Hasher()
        unsafe hasher.combine(bytes: buffer)
        return UInt32(truncatingIfNeeded: hasher.finalize())
    }

    /// The table position for a CRC: its high bits after a multiply, spread over the table.
    @inline(__always)
    private func start(_ crc: UInt32) -> Int {
        Int(truncatingIfNeeded: (UInt64(crc) &* 0x9E37_79B9_7F4A_7C15) >> 32) & (slots.count - 1)
    }

    /// The record of `buffer`'s bytes (their CRC `crc`), or `nil`.
    @inline(__always)
    private func find(_ buffer: UnsafeRawBufferPointer, crc: UInt32) -> Int? {
        let found = unsafe probe(buffer, crc: crc)
        return found >= 0 ? found : nil
    }

    /// The index in ``records`` of `buffer`'s bytes (their CRC `crc`), or the complement (`~`) of the empty slot where
    /// they'd go (`~0` in an empty table).
    @inline(__always)
    private func probe(_ buffer: UnsafeRawBufferPointer, crc: UInt32) -> Int {
        guard !slots.isEmpty else { return ~0 }
        return slots.withUnsafeBufferPointer { slots in
            records.withUnsafeBufferPointer { records in
                let mask = slots.count - 1
                var position = start(crc)
                while true {
                    // Unsafe: `position` is masked to the table; a slot's record is in `records`, its bytes in an
                    // arena `arenas` keeps, `buffer`'s valid for the call.
                    let slot = unsafe slots[position]
                    guard slot.record != 0 else { return ~position }
                    if slot.hash == crc {
                        let index = Int(slot.record) - 1
                        let record = unsafe records[index]
                        if record.count == buffer.count, unsafe memcmp(record.base, buffer.baseAddress!, buffer.count) == 0 {
                            return index
                        }
                    }
                    position = (position + 1) & mask
                }
            }
        }
    }

    /// The first empty slot for a CRC (the table has room).
    private func emptySlot(crc: UInt32) -> Int {
        var position = start(crc)
        while slots[position].record != 0 {
            position = (position + 1) & (slots.count - 1)
        }
        return position
    }

    /// Claims the path at `buffer` (not claimed yet; bytes in a recorded name's arena), at the empty slot `empty`
    /// ``probe(_:crc:)`` gave, unless the table grows first.
    @inline(__always)
    private mutating func insert(_ buffer: UnsafeRawBufferPointer, crc: UInt32, entry: Int, isFolder: Bool, at empty: Int? = nil) {
        var position = empty ?? -1
        if (records.count + 1) * 2 > slots.count {
            reserve(max(16, slots.count))
            position = -1
        }
        if position < 0 { position = emptySlot(crc: crc) }
        // Unsafe: the bytes stay valid in their arena, which `arenas` keeps.
        unsafe records.append(Record(base: buffer.baseAddress!, count: buffer.count, entry: entry, isFolder: isFolder))
        slots[position] = Slot(hash: crc, record: UInt32(truncatingIfNeeded: records.count))
        // A run this long under CRC-32 is forged (or wildly unlucky): hash every name again, keyed.
        if !keyed, (position - start(crc)) & (slots.count - 1) > Self.longestRun {
            keyed = true
            rebuild(capacity: slots.count)
        }
    }

    /// Whether the entry at `index` (recorded) is shadowed.
    func isShadowed(_ index: Int) -> Bool {
        !shadowed.isEmpty && shadowed.contains(index)
    }

    /// Records the next entry (its index is the number recorded before), at `path` (a catalog's name: claims keep it).
    @discardableResult
    mutating func record(_ path: ArchivePath, kind: ArchiveItem.Kind) -> Status {
        let index = recorded
        recorded += 1
        let status = classify(path, kind: kind, index: index)
        if status == .shadowed { shadowed.insert(index) }
        return status
    }

    private mutating func classify(_ path: ArchivePath, kind: ArchiveItem.Kind, index: Int) -> Status {
        // One identity compare per entry (no array element read, retained, or bridging check): `arenas` keeps every
        // arena seen alive, so an identifier stays its arena's.
        let arenaID = ObjectIdentifier(path.arena)
        if arenaID != lastArena {
            if !arenas.contains(where: { ObjectIdentifier($0) == arenaID }) { arenas.append(path.arena) }
            lastArena = arenaID
        }
        // Unsafe: the name's bytes, in its arena, which `arenas` keeps; or its folded form, in `foldArena`.
        var buffer = unsafe path.buffer
        guard buffer.count > 0 else { return .duplicate }
        var (lastSlash, isASCII) = unsafe Self.scan(buffer)
        // The name's arena is fetched only for ``recentClaims`` (not retained and released per name).
        var isFolded = false
        if !isASCII, let folded = unsafe fold(buffer) {
            unsafe buffer = folded
            isFolded = true
            lastSlash = unsafe Self.scan(buffer).lastSlash
        }
        // A named fork isn't a component: it belongs to its file, and claims only its own name.
        if unsafe Self.isNamedFork(buffer) {
            let crc = unsafe hash(buffer)
            if unsafe find(buffer, crc: crc) != nil { return .duplicate }
            unsafe insert(buffer, crc: crc, entry: index, isFolder: false)
            if collectsClaims { recentClaims.append(unsafe ArchivePath(arena: isFolded ? foldArena! : path.arena, buffer: buffer)) }
            return .claimant
        }
        var crc: UInt32
        var parent: UnsafeRawBufferPointer?
        if let parentEnd = lastSlash {
            // Unsafe: the parent's bytes, a prefix of the name in its arena.
            let prefix = unsafe UnsafeRawBufferPointer(rebasing: buffer[..<parentEnd])
            unsafe parent = prefix
            var known = false
            if let folder = unsafe knownFolder, folder.count == parentEnd {
                // Unsafe: the known folder's bytes, in a kept arena, and the name's.
                known = unsafe memcmp(folder.baseAddress!, buffer.baseAddress!, parentEnd) == 0
            }
            if known {
                crc = unsafe hash(buffer)
            } else {
                // The parent is hashed alone only to look it up; the name's CRC continues it.
                let parentHash = unsafe hash(prefix)
                guard unsafe claimFolders(of: path, folded: isFolded, buffer, parentEnd: parentEnd, parentHash: parentHash) else { return .shadowed }
                if keyed {
                    crc = unsafe Self.keyedHash(buffer)
                } else {
                    // Unsafe: the name's bytes; its CRC continues the parent's (CRC-32 then, as before the folders).
                    crc = unsafe SelectorTable.hash(UnsafeRawBufferPointer(rebasing: buffer[parentEnd...]), continuing: parentHash)
                }
            }
        } else {
            crc = unsafe hash(buffer)
        }
        let position = unsafe probe(buffer, crc: crc)
        if position >= 0 {
            guard records[position].entry < 0, kind == .directory else {
                if records[position].isFolder { unsafe knownFolder = buffer }
                return .duplicate
            }
            records[position].entry = Int32(truncatingIfNeeded: index)
        } else {
            unsafe insert(buffer, crc: crc, entry: index, isFolder: kind == .directory, at: slots.isEmpty ? nil : ~position)
        }
        if collectsClaims { recentClaims.append(unsafe ArchivePath(arena: isFolded ? foldArena! : path.arena, buffer: buffer)) }
        unsafe knownFolder = kind == .directory ? buffer : parent
        return .claimant
    }

    /// Claims the folders above a name (its parent ends at `parentEnd`) that nothing claimed, as folders only implied,
    /// unless one claimed already isn't a folder. Only folders resolution can reach count: none past
    /// ``LinkResolver/maximumPathLength`` bytes.
    ///
    /// - Returns: Whether the name isn't shadowed.
    private mutating func claimFolders(
        of path: ArchivePath, folded: Bool, _ buffer: UnsafeRawBufferPointer, parentEnd: Int, parentHash: UInt32
    ) -> Bool {
        // The deepest folder resolution can reach.
        let limit = LinkResolver.maximumPathLength
        guard let deepest = unsafe parentEnd <= limit ? parentEnd : Self.lastSlash(buffer, before: limit + 1) else { return true }
        // Up from it to the first claimed folder (usually the parent, at once): those below it are unclaimed (a claim
        // beneath one claims it too). Each prefix is hashed alone, at most `limit` bytes, only while unclaimed.
        var shallowest = deepest + 1
        var end: Int? = deepest
        // The unclaimed prefixes' hashes, deepest first, for their inserts (the first 16; deeper ones hashed again).
        var hashes = InlineArray<16, UInt32>(repeating: 0)
        var levels = 0
        while let slash = end {
            // Unsafe: a prefix of the name, in its arena.
            let prefix = unsafe UnsafeRawBufferPointer(rebasing: buffer[..<slash])
            let crc = unsafe slash == parentEnd ? parentHash : hash(prefix)
            if let position = unsafe find(prefix, crc: crc) {
                guard records[position].isFolder else { return false }
                break
            }
            if levels < hashes.count { hashes[levels] = crc }
            levels += 1
            shallowest = slash
            end = unsafe Self.lastSlash(buffer, before: slash)
        }
        let wasKeyed = keyed
        var level = levels - 1
        var slash = shallowest
        while slash <= deepest {
            // Unsafe: as above (hashed again once an insert switched the table to keyed hashing).
            let prefix = unsafe UnsafeRawBufferPointer(rebasing: buffer[..<slash])
            let crc = unsafe keyed == wasKeyed && level < hashes.count ? hashes[level] : hash(prefix)
            level -= 1
            unsafe insert(prefix, crc: crc, entry: -1, isFolder: true)
            if collectsClaims { recentClaims.append(unsafe ArchivePath(arena: folded ? foldArena! : path.arena, buffer: prefix)) }
            slash += 1
            // Unsafe: bytes of the name, up to the deepest folder's end.
            while slash < deepest, unsafe buffer[slash] != 0x2F {
                slash += 1
            }
        }
        return true
    }

    /// `buffer` folded to NFD in ``foldArena``, if it's UTF-8 that isn't already; `nil` for a name that's its own
    /// folded form (ASCII, nearly all names, is).
    private mutating func fold(_ buffer: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? {
        guard let folded = unsafe Self.foldedBytes(buffer) else { return nil }
        if foldArena == nil {
            foldArena = NameArena()
            arenas.append(foldArena!)
        }
        return unsafe foldArena!.store(folded)
    }

    /// Whether every byte is below 0x80 (Bytes' vector test).
    @inline(__always)
    private static func isASCII(_ buffer: UnsafeRawBufferPointer) -> Bool {
        // Unsafe: the name's bytes, read within the call.
        unsafe RawSpan(_unsafeBytes: buffer).isASCII
    }

    /// A name's last `/` past its first byte, and whether it's all ASCII: one pass, sixteen bytes at a time (the last
    /// load overlapping the one before), instead of a byte loop back from the end and a second pass for ASCII.
    @inline(__always)
    private static func scan(_ buffer: UnsafeRawBufferPointer) -> (lastSlash: Int?, isASCII: Bool) {
        let count = buffer.count
        guard count >= 16 else {
            var high: UInt8 = 0
            var last = 0
            for offset in 0..<count {
                // Unsafe: a byte within the buffer.
                let byte = unsafe buffer[offset]
                high |= byte
                if byte == 0x2F { last = offset }
            }
            return (last > 0 ? last : nil, high < 0x80)
        }
        var high = SIMD16<UInt8>()
        var last = 0
        var offset = 0
        while true {
            let start = Swift.min(offset, count - 16)
            // Unsafe: sixteen bytes within the buffer (`start` ≤ count - 16).
            let lanes = unsafe buffer.loadUnaligned(fromByteOffset: start, as: SIMD16<UInt8>.self)
            high |= lanes
            let slashes = ByteLanes(lanes).matching(0x2F).nibbleMask
            if slashes != 0 { last = start + (63 - slashes.leadingZeroBitCount) >> 2 }
            offset = start + 16
            if offset >= count { break }
        }
        return (last > 0 ? last : nil, !ByteMatches(highBits: high).any)
    }

    /// `buffer`'s NFD form, where it's UTF-8 and differs; else `nil`.
    static func foldedBytes(_ buffer: UnsafeRawBufferPointer) -> [UInt8]? {
        // Unsafe: the name's bytes, read within the call.
        guard unsafe !isASCII(buffer), let text = unsafe String(validating: buffer, as: UTF8.self) else { return nil }
        let folded = Array(text.decomposedStringWithCanonicalMapping.utf8)
        return unsafe folded.elementsEqual(buffer) ? nil : folded
    }

    /// `bytes` in their folded form (``foldedBytes(_:)``).
    static func folded(_ bytes: [UInt8]) -> [UInt8] {
        // Unsafe: the bytes, read within the call.
        bytes.withUnsafeBytes { unsafe foldedBytes($0) } ?? bytes
    }

    /// Whether a name is a file's named fork (`…/..namedfork/rsrc`).
    @inline(__always)
    private static func isNamedFork(_ buffer: UnsafeRawBufferPointer) -> Bool {
        // `/..namedfork/rsrc` is 17 bytes; its last eight, `ork/rsrc`, are tested first as one word (reading the
        // suffix's global costs a lazy-initialization check).
        guard buffer.count > 17,
              // Unsafe: the name's last eight bytes.
              UInt64(littleEndian: unsafe buffer.loadUnaligned(fromByteOffset: buffer.count - 8, as: UInt64.self)) == 0x6372_7372_2F6B_726F
        else { return false }
        let suffix = resourceForkSuffix
        // Unsafe: the name's last bytes, read within the call.
        return suffix.withUnsafeBytes { unsafe memcmp(buffer.baseAddress! + (buffer.count - suffix.count), $0.baseAddress!, suffix.count) == 0 }
    }

    /// The last `/` before `end`, past the name's first byte.
    private static func lastSlash(_ buffer: UnsafeRawBufferPointer, before end: Int) -> Int? {
        var position = end - 1
        // Unsafe: bytes of the name, `position` within it.
        while position > 0, unsafe buffer[position] != 0x2F {
            position -= 1
        }
        return position > 0 ? position : nil
    }

    /// The claim of the path `name` (normalized bytes), looked up without storing the name.
    func claim(_ name: ArraySlice<UInt8>) -> Claim? {
        // Unsafe: `buffer` is valid for the lookup, which keeps nothing of it.
        name.withUnsafeBytes { unsafe claim(at: $0) }
    }

    /// The claim of the path at `buffer` (normalized bytes, valid for the call).
    private func claim(at buffer: UnsafeRawBufferPointer) -> Claim? {
        guard buffer.count > 0 else { return nil }
        if let folded = unsafe Self.foldedBytes(buffer) {
            // Unsafe: the folded bytes, valid within the call.
            return folded.withUnsafeBytes { unsafe claim(at: $0) }
        }
        guard let position = unsafe find(buffer, crc: hash(buffer)) else { return nil }
        return Claim(entry: Int(records[position].entry), isFolder: records[position].isFolder)
    }

    /// The entry claiming `path` (a recorded name), or `nil` (unclaimed, or a folder only implied).
    func claimant(of path: ArchivePath) -> Int? {
        // Unsafe: the name's bytes, which `path` keeps alive for the call.
        guard let claim = unsafe claim(at: path.buffer), claim.entry >= 0 else { return nil }
        return claim.entry
    }

    /// Resolves components from `sources` in order (a folder, then a link's target), following links where the file
    /// system would: at most ``LinkResolver/maximumHops`` (counting `hops` already followed), each target relative,
    /// at most ``LinkResolver/maximumPathLength`` bytes, as is the path resolved.
    ///
    /// Work is bounded: every source is at most `maximumPathLength` bytes, at most `maximumHops` sources are pushed,
    /// and the resolved path never grows past `maximumPathLength`, so a name costs at most about 33 × 1,023 component
    /// bytes, each looked up in a path of at most 1,023.
    func resolve(_ sources: [[UInt8]], hops startingHops: Int, followingLast: Bool, in catalog: ArchiveCatalog) -> Resolution {
        var stack: [(bytes: [UInt8], offset: Int)] = sources.reversed().map { ($0, 0) }
        var resolved: [UInt8] = []
        resolved.reserveCapacity(256)
        // Each resolved component's start in `resolved` (where its separator goes): every one is a folder.
        var starts: [Int] = []
        var hops = startingHops
        var found: Claim?
        while let component = Self.nextComponent(&stack) {
            if component.count == 1, component.first == 0x2E { continue }
            if component.count == 2, component.first == 0x2E, component.last == 0x2E {
                // Past the root fails; what's popped is a folder (anything else fails before a `..` can follow it).
                guard let start = starts.popLast() else { return .failed }
                resolved.removeSubrange(start...)
                found = resolved.isEmpty ? nil : claim(resolved[...])
                continue
            }
            let start = resolved.count
            if !resolved.isEmpty { resolved.append(0x2F) }
            resolved.append(contentsOf: component)
            guard resolved.count <= LinkResolver.maximumPathLength else { return .failed }
            guard let claim = claim(resolved[...]) else { return .unclaimed(resolved) }
            found = claim
            if claim.isFolder {
                starts.append(start)
                continue
            }
            let last = Self.isExhausted(stack)
            if catalog.kinds[claim.entry] == .symbolicLink, followingLast || !last {
                hops += 1
                guard hops <= LinkResolver.maximumHops, let target = catalog[claim.entry].linkTarget, target.count > 0,
                      target.count <= LinkResolver.maximumPathLength else { return .failed }
                // Unsafe: the target's bytes, copied within the call.
                let bytes = unsafe Self.target(Array(target.buffer))
                guard bytes.first != 0x2F else { return .failed }
                resolved.removeSubrange(start...)
                found = resolved.isEmpty ? nil : self.claim(resolved[...])
                stack.append((bytes, 0))
                continue
            }
            // Nothing follows what isn't a folder (`ENOTDIR`).
            guard last else { return .failed }
        }
        guard !resolved.isEmpty, let found else { return .failed }
        return found.entry < 0 ? .impliedFolder(resolved) : .entry(found.entry, followedLink: hops > startingHops)
    }

    /// A link's target as a source: one ending in `/` names a folder, so it gets a `.` the resolution must pass through
    /// (a file there fails, `ENOTDIR`, as on disk).
    static func target(_ bytes: [UInt8]) -> [UInt8] {
        bytes.last == 0x2F ? bytes + [0x2E] : bytes
    }

    /// The next non-empty component of the innermost source, sources that are used up dropped.
    private static func nextComponent(_ stack: inout [(bytes: [UInt8], offset: Int)]) -> ArraySlice<UInt8>? {
        while let top = stack.last {
            var start = top.offset
            while start < top.bytes.count, top.bytes[start] == 0x2F {
                start += 1
            }
            guard start < top.bytes.count else {
                stack.removeLast()
                continue
            }
            let end = top.bytes[start...].firstIndex(of: 0x2F) ?? top.bytes.count
            stack[stack.count - 1].offset = end
            return top.bytes[start..<end]
        }
        return nil
    }

    /// Whether no component is left in any source.
    private static func isExhausted(_ stack: [(bytes: [UInt8], offset: Int)]) -> Bool {
        stack.allSatisfy { source in source.bytes[source.offset...].allSatisfy { $0 == 0x2F } }
    }
}

extension EntrySelection {
    /// The names a selector stands for as a literal path, to resolve through links: its escapes removed where the
    /// selection took them so (not with `literal`), in each normalization form.
    func literalForms(of selector: ArchivePath) -> [ArchivePath] {
        let named = unescapedSelectors.contains(selector) ? Self.unescaped(selector) : selector
        var forms: [ArchivePath] = []
        Self.appendNormalizationForms(of: named, in: NameArena(chunkSize: 0), to: &forms)
        return forms
    }
}

/// Links inside one catalog's archive, resolved as the expanded tree's file system would resolve them: symbolic links in
/// a path's components (inside the archive only) and hard links to the entry carrying their data. Built once per catalog
/// (its paths' claims, ``PathClaims``, and each hard-link cluster's carrier), then cheap per lookup.
///
/// The file system's rules: at most 32 links followed (`MAXSYMLINKS`); a target or path longer than 1,023 bytes doesn't
/// resolve, nor an absolute target, `..` past the root, or a component (`..` included) after one that isn't a folder.
/// Entries resolve as expanding would write them: a path's first entry, never one beneath an earlier link or file.
public struct LinkResolver: Sendable {
    public let catalog: ArchiveCatalog
    /// Each path's claim, and each entry's status.
    let claims: PathClaims
    /// Each hard-link cluster's first file carrying its data.
    let carriers: [UInt64: Int]

    /// `MAXSYMLINKS`.
    static let maximumHops = 32
    /// `MAXPATHLEN` less its terminator: no target or path longer resolves (none could on disk).
    static let maximumPathLength = 1023

    public init(_ catalog: ArchiveCatalog) {
        self.catalog = catalog
        claims = PathClaims(catalog)
        var carriers: [UInt64: Int] = [:]
        for (position, cluster) in catalog.hardLinkClusters where catalog.kinds[position] == .file {
            if let carrier = carriers[cluster], carrier < position { continue }
            carriers[cluster] = position
        }
        self.carriers = carriers
    }

    /// The entry `path` names once its components' links are followed (and its last component's when `followingLast`),
    /// a hard link's data entry for one; `nil` if it names none inside the archive.
    public func resolve(_ path: ArchivePath, followingLast: Bool = true) -> Int? {
        guard case let .entry(found)? = destination(of: path, followingLast: followingLast) else { return nil }
        return found
    }

    /// What the symbolic link at `position` points to: its own target (not its name's first entry), from its folder.
    public func target(ofLink position: Int) -> Int? {
        guard case let .entry(found)? = destination(ofLink: position) else { return nil }
        return found
    }

    /// What a path or link leads to: an entry (a hard link's data entry), or a folder no entry names, only implied by
    /// the names under it (the path resolved).
    enum Destination {
        case entry(Int)
        case impliedFolder([UInt8])
    }

    /// What `path` leads to (``resolve(_:followingLast:)``, an implied folder included).
    func destination(of path: ArchivePath, followingLast: Bool = true) -> Destination? {
        guard path.count <= Self.maximumPathLength else { return nil }
        // Unsafe: the name's bytes, copied within the call.
        return destination(claims.resolve([unsafe Array(path.buffer)], hops: 0, followingLast: followingLast, in: catalog))
    }

    /// What the symbolic link at `position` leads to (``target(ofLink:)``, an implied folder included).
    func destination(ofLink position: Int) -> Destination? {
        guard let target = catalog[position].linkTarget, target.count > 0, target.count <= Self.maximumPathLength else { return nil }
        // Unsafe: the names' bytes, copied within the call.
        guard unsafe target.buffer.first != 0x2F else { return nil }
        let name = unsafe Array(catalog.path(at: position).buffer)
        let folder = name.lastIndex(of: 0x2F).map { Array(name[..<$0]) } ?? []
        return unsafe destination(claims.resolve([folder, PathClaims.target(Array(target.buffer))], hops: 1, followingLast: true, in: catalog))
    }

    private func destination(_ resolution: PathClaims.Resolution) -> Destination? {
        switch resolution {
        case let .entry(found, _): dataEntry(for: found).map { .entry($0) }
        case let .impliedFolder(path): .impliedFolder(path)
        case .unclaimed, .failed: nil
        }
    }

    /// Whether the claims hash names keyed: names forged to one CRC-32 made a probe run too long.
    package var usesKeyedHashing: Bool { claims.isKeyed }

    /// Whether the entry at `position` is given by a selection: not shadowed by an earlier link or file.
    func isVisible(_ position: Int) -> Bool {
        !claims.isShadowed(position)
    }

    /// The entry carrying a hard link's data: a tar link's target (through chains of them), or its cluster's carrier;
    /// any other entry itself. `nil` for a link to nothing or to itself.
    public func dataEntry(for start: Int) -> Int? {
        var position = start
        for _ in 0...Self.maximumHops {
            guard catalog.kinds[position] == .hardLink else { return position }
            if let target = catalog[position].linkTarget {
                // Unsafe: the target's bytes, read within the call.
                let name = unsafe ArchivePath.normalized(Array(target.buffer)[...])
                guard let next = lookup(name), next != position else { return nil }
                position = next
            } else if let cluster = catalog.hardLinkClusters[position], let carrier = carriers[cluster] {
                return carrier
            } else {
                return nil
            }
        }
        return nil
    }

    /// Whether the hard link at `position` is a name of an empty file: a cluster without data anywhere (cpio gives
    /// every name of an empty hard-linked file size 0).
    func isEmptyClusterFile(_ position: Int) -> Bool {
        catalog.kinds[position] == .hardLink && catalog.hardLinkClusters[position] != nil && (catalog[position].size ?? 0) == 0
    }

    /// The entries under the folder at `folder` (every depth) that a selection gives, in archive order.
    ///
    /// Names are compared folded (NFD), as claims are: a folder reached in one normalization form has the names
    /// stored in the other under it. A name matching the folded prefix byte for byte matches folded (NFD leaves a
    /// prefix ending in `/` as it is); one that doesn't can only match folded if a byte up to the prefix's length
    /// isn't ASCII (folding changes nothing before a name's first non-ASCII byte), so only those are folded.
    func descendants(of folder: [UInt8]) -> [Int] {
        var prefix = PathClaims.folded(folder)
        prefix.append(0x2F)
        return prefix.withUnsafeBytes { prefix in
            catalog.indices.filter { candidate in
                guard isVisible(candidate) else { return false }
                // Unsafe: the name's bytes, in the catalog's arena, read within the call.
                let name = unsafe catalog.path(at: candidate).buffer
                if name.count > prefix.count, unsafe memcmp(name.baseAddress!, prefix.baseAddress!, prefix.count) == 0 { return true }
                // Unsafe: as above.
                let head = unsafe UnsafeRawBufferPointer(rebasing: name[..<Swift.min(name.count, prefix.count)])
                guard unsafe !RawSpan(_unsafeBytes: head).isASCII, let folded = unsafe PathClaims.foldedBytes(name) else { return false }
                // Unsafe: the folded bytes, read within the call.
                return folded.count > prefix.count && folded.withUnsafeBytes { unsafe memcmp($0.baseAddress!, prefix.baseAddress!, prefix.count) == 0 }
            }
        }
    }

    /// The entry named `name` (normalized bytes): the path's claimant.
    func lookup(_ name: ArraySlice<UInt8>) -> Int? {
        guard let claim = claims.claim(name), claim.entry >= 0 else { return nil }
        return claim.entry
    }
}

/// A walk's resolution of exact selectors through symbolic links, against the paths claimed so far (``PathClaims``), so
/// the walk can stop once each is found and give what a whole walk's ``LinkResolver`` would.
///
/// Each selector's literal forms are probes. A probe rests until a symbolic link claims one of its folders (a path
/// reached without links matches directly as its entry comes). Then it resolves against the claims so far: to an entry
/// (the one arriving: read; an earlier one, or a hard link: found behind the walk, read afterwards from the catalog), to
/// nothing for good, or to a path not claimed yet, which it waits on. Claims only grow and never change, so what a
/// waiting probe resolves to changes only once that path is claimed (by its entry, a link, a file, or a name beneath it
/// implying a folder): it resolves again then.
struct WalkLinkResolution {
    /// What a probe found.
    struct Outcome {
        var selector: Int
        /// Whether its entry was behind the walk (or a hard link): read afterwards; else the entry arriving.
        var behind: Bool
    }

    /// Each probe's selector and form.
    private var probes: [(selector: Int, form: [UInt8])] = []
    /// Each form's folders, to their probes: a symbolic link claiming one sets them resolving.
    private var folders: [ArchivePath: [Int]] = [:]
    /// Paths probes wait on, to the probes.
    private var waiting: [ArchivePath: [Int]] = [:]
    private var due: [Int] = []
    /// What the last ``update(entry:status:claims:catalog:matched:)`` found, for selectors not matched before.
    private(set) var outcomes: [Outcome] = []

    init(_ selection: EntrySelection) {
        for (selector, path) in selection.selectors.enumerated() {
            for form in selection.literalForms(of: path) {
                // Unsafe: the form's bytes, copied within the call.
                let bytes = unsafe Array(form.buffer)
                let probe = probes.count
                probes.append((selector, bytes))
                // Keyed by folded paths, as claims are (a form's NFC and NFD folders are one).
                let folded = PathClaims.folded(bytes)
                for end in folded.indices where end > 0 && folded[end] == 0x2F {
                    folders[ArchivePath(bytes: folded[..<end]), default: []].append(probe)
                }
            }
        }
    }

    /// Whether a probe waits on a path not claimed yet: only then do the walk's new claims matter (else only a
    /// symbolic link does).
    var isWaiting: Bool { !waiting.isEmpty }

    /// After the entry at `entry` was recorded in `claims` (its new claims in ``PathClaims/recentClaims``, collected
    /// while ``isWaiting``): the probes it concerns resolved again, into ``outcomes``.
    mutating func update(entry: Int, status: PathClaims.Status, claims: PathClaims, catalog: ArchiveCatalog, matched: [Bool]) {
        outcomes.removeAll(keepingCapacity: true)
        let activates = status == .claimant && catalog.kinds[entry] == .symbolicLink && !folders.isEmpty
        guard activates || !waiting.isEmpty && !claims.recentClaims.isEmpty else { return }
        due.removeAll(keepingCapacity: true)
        if !waiting.isEmpty {
            for path in claims.recentClaims {
                if let probes = waiting.removeValue(forKey: path) { due += probes }
            }
        }
        // Unsafe: the link's name, copied within the call.
        if activates, let probes = folders.removeValue(forKey: ArchivePath(bytes: PathClaims.folded(unsafe Array(catalog.path(at: entry).buffer)))) {
            due += probes
        }
        for probe in due where !matched[probes[probe].selector] && !outcomes.contains(where: { $0.selector == probes[probe].selector }) {
            switch claims.resolve([probes[probe].form], hops: 0, followingLast: true, in: catalog) {
            case let .entry(position, followedLink):
                // An alias landing on a hard link gives its data entry's item, as the catalog's resolver does.
                let arriving = position == entry && !(followedLink && catalog.kinds[position] == .hardLink)
                outcomes.append(Outcome(selector: probes[probe].selector, behind: !arriving))
            case let .impliedFolder(path), let .unclaimed(path):
                waiting[ArchivePath(bytes: PathClaims.folded(path)), default: []].append(probe)
            case .failed:
                break
            }
        }
    }
}

// MARK: Reading through links

/// What a read gives after its main pass, for its links and the selectors only links reach.
struct LinkPlan {
    /// Each data entry, and the items given its contents (a link's own item, or the entry a path resolved to).
    var names: [Int: [ArchiveItem]] = [:]
    /// Items given without contents (links that don't resolve, folders) or as empty files (empty clusters' names).
    var withoutContents: [(item: ArchiveItem, verification: Verification)] = []
    /// Selectors no link reaches either.
    var unmatched: [ArchivePath] = []
    /// Whether something didn't resolve: a catalog of a walk stopped early may lack what it names.
    var hasUnresolved = false
    /// Expected bytes: each data entry's size, once per item given it.
    var expectedBytes = 0
    var itemCount = 0

    init(_ resolver: LinkResolver, deferred: [ArchiveItem], unmatched selectors: [ArchivePath], selection: EntrySelection?, given: Set<Int>) {
        let catalog = resolver.catalog
        let subtrees = selection?.scope == .subtrees
        var bare: Set<Int> = []
        func giveBare(_ item: ArchiveItem, _ verification: Verification) {
            guard !given.contains(item.index), bare.insert(item.index).inserted else { return }
            withoutContents.append((item, verification))
        }
        func give(_ data: Int, as item: ArchiveItem) {
            // An entry already given under its own name, or given this item, isn't given again.
            if data == item.index, given.contains(data) { return }
            if names[data]?.contains(where: { $0.index == item.index }) == true { return }
            names[data, default: []].append(item)
            expectedBytes = expectedBytes &+ (catalog[data].size ?? 0)
            itemCount += 1
        }
        // Folders whose subtree was given: their entries are given under their own names, so once is enough (many links
        // to one folder scan the catalog once).
        var givenSubtrees: Set<[UInt8]> = []
        func giveSubtree(of folder: [UInt8]) {
            guard givenSubtrees.insert(folder).inserted else { return }
            for position in resolver.descendants(of: folder) {
                let item = catalog[position]
                switch item.kind {
                case .file: give(position, as: item)
                case .hardLink:
                    if let data = resolver.dataEntry(for: position) { give(data, as: item) } else { giveBare(item, .unchecked(.noContents)) }
                case .symbolicLink:
                    // Links inside a subtree are given with their target's contents, never followed into folders.
                    if let data = resolver.target(ofLink: position), catalog.kinds[data] != .directory {
                        give(data, as: item)
                    } else {
                        giveBare(item, .unchecked(.noContents))
                    }
                case .directory, .other: giveBare(item, .unchecked(.noContents))
                }
            }
        }
        /// A folder's path, its entry's or an implied one's.
        func path(of folder: Int) -> [UInt8] {
            // Unsafe: the name's bytes, copied within the call.
            unsafe Array(catalog.path(at: folder).buffer)
        }
        for link in deferred {
            let destination = link.kind == .symbolicLink
                ? resolver.destination(ofLink: link.index) : resolver.dataEntry(for: link.index).map { .entry($0) }
            switch destination {
            case nil:
                if resolver.isEmptyClusterFile(link.index) {
                    giveBare(link, .unchecked(.noChecksum))
                } else {
                    hasUnresolved = true
                    giveBare(link, .unchecked(.noContents))
                }
            case let .impliedFolder(folder)?:
                // A folder only implied by names under it is a folder all the same.
                giveBare(link, .unchecked(.noContents))
                if subtrees { giveSubtree(of: folder) }
            case let .entry(data)? where catalog.kinds[data] == .directory:
                giveBare(link, .unchecked(.noContents))
                if subtrees { giveSubtree(of: path(of: data)) }
            case let .entry(data)?:
                give(data, as: link)
            }
        }
        for selector in selectors {
            // Its literal path (escapes removed where it was compiled so), in whichever normalization form resolves.
            let forms = selection?.literalForms(of: selector) ?? [selector]
            switch forms.lazy.compactMap({ resolver.destination(of: $0) }).first {
            case let .impliedFolder(folder)? where subtrees:
                giveSubtree(of: folder)
            case nil, .impliedFolder?:
                // An implied folder has no entry to give (a later one may name it).
                hasUnresolved = true
                unmatched.append(selector)
            case let .entry(data)? where catalog.kinds[data] == .directory:
                giveBare(catalog[data], .unchecked(.noContents))
                if subtrees { giveSubtree(of: path(of: data)) }
            case let .entry(data)?:
                give(data, as: catalog[data])
            }
        }
    }
}

extension Archive {
    /// ``read(_:options:into:)`` following links: links are kept from the sink during the main read, then given with
    /// what they link to, each data entry decoded once for all the items given it.
    func readFollowingLinks<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout sending Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        var deferring = LinkDeferringSink(base: consume sink)
        var result: ContentReadResult
        do throws(ArchiveError) {
            result = try await reading.read(request, options: options, into: &deferring)
        } catch {
            sink = deferring.base
            throw error
        }
        let deferred = deferring.deferred
        let given = deferring.given
        if deferring.baseStopped { result.stoppedEarly = true }
        sink = deferring.base
        result.catalog?.archiveID = id
        guard !result.stoppedEarly, !deferred.isEmpty || !result.unmatched.isEmpty else { return result }

        var catalog: ArchiveCatalog = if let made = result.catalog {
            made
        } else if case let .items(_, of) = request.entries {
            of
        } else {
            try await self.catalog(options: options)
        }
        let selection: EntrySelection? = if case let .selection(selection) = request.entries { selection } else { nil }
        var plan = LinkPlan(LinkResolver(catalog), deferred: deferred, unmatched: result.unmatched, selection: selection, given: given)
        // A walk stopped early knows only the entries before its stop: what didn't resolve may be after it. (A walk's
        // catalog is a prefix of the whole one, so its indices stay valid.)
        if !catalog.isComplete, plan.hasUnresolved {
            catalog = try await self.catalog(options: options)
            result.catalog = catalog
            plan = LinkPlan(LinkResolver(catalog), deferred: deferred, unmatched: result.unmatched, selection: selection, given: given)
        }
        result.unmatched = plan.unmatched

        for (item, verification) in plan.withoutContents {
            let flow = sink.begin(item)
            if flow == .stop || sink.end(item, verification: verification) == .stop {
                result.stoppedEarly = true
                return result
            }
        }
        let progress = options.progress?.slot(0)
        options.progress?.addExpected(entries: plan.itemCount, bytes: plan.expectedBytes)
        var passOptions = options
        passOptions.progress = nil
        var pending = plan.names
        while !pending.isEmpty {
            let again = ContentRequest(.items(pending.keys.sorted(), of: catalog), range: request.range, occurrence: .all, followsLinks: false)
            var fanOut = FanOutSink(base: consume sink, names: pending, progress: progress)
            do throws(ArchiveError) {
                let pass = try await reading.read(again, options: passOptions, into: &fanOut)
                let stopped = pass.stoppedEarly || fanOut.stopped
                pending = fanOut.retry
                sink = fanOut.base
                if stopped {
                    result.stoppedEarly = true
                    break
                }
            } catch {
                sink = fanOut.base
                throw error
            }
        }
        return result
    }
}

// MARK: Sinks

/// A sink that keeps links from the sink it wraps, to be read after through what they link to, under their name: hard
/// links (their data is another entry's), and symbolic links whose target the catalog knows (a format whose catalog
/// doesn't, 7z's, gives the target as the link's contents). Records the items it gave, and whether the base stopped.
struct LinkDeferringSink<Base: ContentSink & ~Copyable>: ContentSink, ~Copyable {
    var base: Base
    var deferred: [ArchiveItem] = []
    var given: Set<Int> = []
    var baseStopped = false
    var skipping = false

    mutating func begin(_ item: ArchiveItem) -> ContentFlow {
        guard item.kind != .hardLink, item.kind != .symbolicLink || item.linkTarget == nil else {
            deferred.append(item)
            skipping = true
            return .skipEntry
        }
        skipping = false
        given.insert(item.index)
        return record(base.begin(item))
    }

    mutating func piece(_ bytes: RawSpan) -> ContentFlow {
        skipping ? .skipEntry : record(base.piece(bytes))
    }

    mutating func end(_ item: ArchiveItem, verification: Verification) -> ContentFlow {
        guard !skipping else {
            skipping = false
            return .continue
        }
        return record(base.end(item, verification: verification))
    }

    private mutating func record(_ flow: ContentFlow) -> ContentFlow {
        if flow == .stop { baseStopped = true }
        return flow
    }
}

/// A sink giving each entry to the sink it wraps under every item named for it: the first as it's decoded, the others
/// from its bytes held meanwhile (up to ``holdLimit``; an entry larger leaves its other items to another pass).
struct FanOutSink<Base: ContentSink & ~Copyable>: ContentSink, ~Copyable {
    var base: Base
    /// The items each entry is given as, by the entry's index.
    let names: [Int: [ArchiveItem]]
    let progress: ExtractionProgress.Slot?
    /// Items left for another pass (their entry was too large to hold), by entry.
    var retry: [Int: [ArchiveItem]] = [:]
    var stopped = false
    private var current: [ArchiveItem] = []
    private var entry = 0
    private var held: [UInt8] = []
    private var holding = false
    private var firstSkipped = false

    static var holdLimit: Int { 64 << 20 }

    init(base: consuming Base, names: [Int: [ArchiveItem]], progress: ExtractionProgress.Slot?) {
        self.base = base
        self.names = names
        self.progress = progress
    }

    mutating func begin(_ item: ArchiveItem) -> ContentFlow {
        entry = item.index
        current = names[item.index] ?? [item]
        held.removeAll(keepingCapacity: true)
        holding = current.count > 1
        let flow = base.begin(current[0])
        if flow == .stop {
            stopped = true
            return .stop
        }
        firstSkipped = flow == .skipEntry
        return firstSkipped && !holding ? .skipEntry : .continue
    }

    mutating func piece(_ bytes: RawSpan) -> ContentFlow {
        progress?.add(entries: 0, bytes: bytes.byteCount)
        if holding {
            if held.count + bytes.byteCount > Self.holdLimit {
                holding = false
                held = []
                retry[entry] = Array(current.dropFirst())
            } else {
                // Unsafe: the piece's bytes, copied within the call.
                bytes.withUnsafeBytes { unsafe held.append(contentsOf: $0) }
            }
        }
        if !firstSkipped {
            switch base.piece(bytes) {
            case .stop:
                stopped = true
                return .stop
            case .skipEntry: firstSkipped = true
            case .continue: break
            }
        }
        return firstSkipped && !holding ? .skipEntry : .continue
    }

    mutating func end(_ item: ArchiveItem, verification: Verification) -> ContentFlow {
        progress?.add(entries: 1, bytes: 0)
        if base.end(current[0], verification: verification) == .stop {
            stopped = true
            return .stop
        }
        guard holding else { return .continue }
        for name in current.dropFirst() {
            progress?.add(entries: 1, bytes: held.count)
            let flow = base.begin(name)
            if flow == .stop {
                stopped = true
                return .stop
            }
            if flow == .continue, !held.isEmpty {
                // Unsafe: the held bytes, given for the call.
                let pieceFlow = held.withUnsafeBytes { unsafe base.piece(RawSpan(_unsafeBytes: $0)) }
                if pieceFlow == .stop {
                    stopped = true
                    return .stop
                }
            }
            if base.end(name, verification: verification) == .stop {
                stopped = true
                return .stop
            }
        }
        return .continue
    }
}
