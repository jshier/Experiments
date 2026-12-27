import Bytes
#if canImport(Darwin)
import CoreFoundation
import Darwin
#elseif canImport(Glibc)
import Foundation // `NameFold`'s Unicode folding (Core Foundation's, on Darwin)
import Glibc
#endif

// Which entries are one item on the destination's volume (``DuplicatePolicy``). No folding function matches every
// volume (APFS folds σ/ς and ß/ss, which `lowercased()` doesn't; HFS+ keeps the Kelvin sign apart from K; exFAT keeps
// combining marks in different orders apart; FAT folds no non-ASCII case), so the planner claims every planned path
// under a deliberately generous fold, and the volume confirms each candidate: the two parents are the same directory
// (their inodes), and the two names collide when created in a private probe directory. Exact on every volume, at a few
// calls per candidate and none otherwise.

// MARK: - The fold

/// The generous fold's hash: every pair of names any volume treats as one hashes alike (and some no volume does).
///
/// ASCII is folded byte by byte (capitals lowered), eight bytes at a time, with no allocation. Anything else goes
/// through Core Foundation: uppercased, then case, diacritic, and width folding (which decomposes what it folds), then
/// compatibility decomposition (NFKD), HFS+'s ignorable characters removed, and the result's UTF-8 hashed the same way, so an ASCII name hashes alike either way. Invalid UTF-8 is
/// hashed as it is (capitals lowered). The hash is `Hasher`'s (SipHash, keyed per process): a crafted pair can't be
/// precomputed, and equal hashes are only candidates.
/// Public for formats that number names which would collide: hashes compare as the generous fold does.
public enum NameFold {
    /// What folding non-ASCII names reuses: one mutable string, and its folded bytes (each grows to the longest name).
    /// Made on the first non-ASCII name; the planner's alone.
    @safe
    public final class Scratch {
        public init() {}

        var bytes: [UInt8] = []
        #if canImport(Darwin)
        var string: CFMutableString?
        /// A mutable string over `characters`, which it folds in place (``hashUnicode(_:scratch:)``): no allocation per
        /// name. Made on the first name it takes.
        var external: CFMutableString?
        /// `external`'s UTF-16 storage: ``externalCapacity`` units, this scratch's to free.
        @unsafe var characters: UnsafeMutablePointer<UniChar>?

        deinit {
            // Unsafe: the buffer this scratch allocated; `external`, which uses it, goes with the scratch.
            unsafe characters?.deallocate()
        }
        #endif
    }

    /// The longest name (UTF-8 bytes) folded in the external buffer; longer ones take the copying path.
    static var externalNameLimit: Int { 1024 }
    /// The buffer's UTF-16 units: 32 for each of ``externalNameLimit``'s, past the most any character grows under the
    /// fold (U+FDFA's compatibility decomposition: 18). A string outgrowing its external buffer is copied by Core
    /// Foundation into storage of its own, which then leaked (measured, 2026-11-28): the bound keeps that from happening,
    /// and the pointer is checked after every fold anyway.
    static var externalCapacity: Int { 32 * externalNameLimit }

    /// The fold's hash of `bytes`.
    @inline(__always)
    public static func hash(_ bytes: RawSpan, scratch: inout Scratch?) -> UInt64 {
        if bytes.isASCII { return hashLowered(bytes) }
        return hashUnicode(bytes, scratch: &scratch)
    }

    /// A non-ASCII name's hash, the scratch made on the first (out of line, with its allocation).
    @inline(never)
    static func hashUnicode(_ bytes: RawSpan, scratch: inout Scratch?) -> UInt64 {
        let reused = scratch ?? Scratch()
        scratch = reused
        return hashUnicode(bytes, scratch: reused)
    }

    /// Each byte from `A` to `Z` lowered (by its 0x20 bit); every other byte, non-ASCII included, as it is.
    @inline(__always)
    static func lowered(_ word: UInt64) -> UInt64 {
        let ones: UInt64 = 0x0101_0101_0101_0101
        let high: UInt64 = 0x8080_8080_8080_8080
        let low = word & ~high
        // A byte's high bit after adding: its low 7 bits are at least `A` (0x41), and at least `[` (0x5B). No carry
        // crosses bytes (at most 0x7F + 0x3F).
        let fromA = low &+ (0x80 - 0x41) &* ones
        let pastZ = low &+ (0x80 - 0x5B) &* ones
        let capitals = fromA & ~pastZ & ~word & high
        return word | (capitals >> 2)
    }

    /// The hash of `bytes` with ASCII capitals lowered.
    @inline(__always)
    static func hashLowered(_ bytes: RawSpan) -> UInt64 {
        var hasher = Hasher()
        let count = bytes.byteCount
        var offset = 0
        while offset &+ 8 <= count {
            // Unsafe: an unchecked, unaligned 8-byte load. Safe: `offset + 8 <= count`, within the span.
            hasher.combine(lowered(unsafe bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: UInt64.self)))
            offset &+= 8
        }
        if offset < count {
            var tail: UInt64 = 0
            var shift: UInt64 = 0
            while offset < count {
                tail |= UInt64(bytes.byte(at: offset)) << shift
                shift &+= 8
                offset &+= 1
            }
            hasher.combine(lowered(tail))
        }
        hasher.combine(count)
        return UInt64(UInt(bitPattern: hasher.finalize()))
    }

    /// A name with non-ASCII bytes: uppercased, folded (lowercase, diacritics, width), NFKD, HFS+'s ignorable
    /// characters removed, then hashed as an ASCII one is. (An NFKD first, as the plan had it, cost 45% more and changed
    /// none of the review's pairs: diacritic folding decomposes what it folds.) The name's own string allocates (one
    /// object, its bytes not copied: Core Foundation's validation); the mutable string and the bytes are reused. Out of
    /// line.
    @inline(never)
    static func hashUnicode(_ bytes: RawSpan, scratch: Scratch) -> UInt64 {
        if bytes.byteCount <= externalNameLimit, let hash = hashInPlace(bytes, scratch: scratch) { return hash }
        return hashCopying(bytes, scratch: scratch)
    }

    /// Both ways of folding `bytes` (tests: they must agree): in place (nil past ``externalNameLimit``), and copying.
    package static func hashesForTesting(_ bytes: RawSpan) -> (inPlace: UInt64?, copying: UInt64) {
        let scratch = Scratch()
        let inPlace = bytes.byteCount <= externalNameLimit ? hashInPlace(bytes, scratch: scratch) : nil
        return (inPlace, hashCopying(bytes, scratch: scratch))
    }

    #if !canImport(Darwin)
    /// Linux's fold, through Foundation's `String` (Core Foundation isn't public there): the same steps as Darwin's
    /// (uppercased, then case, diacritic, and width folding, then NFKD, HFS+'s ignorables removed), a few allocations
    /// per non-ASCII name. A generous hash is all it must be: equal hashes are only candidates the volume is asked about.
    static func hashCopying(_ bytes: RawSpan, scratch: Scratch) -> UInt64 {
        // Unsafe: the span's bytes, read to make a `String`. Safe: valid inside `withUnsafeBytes`.
        guard let string = bytes.withUnsafeBytes({ unsafe String(validating: $0, as: UTF8.self) }) else { return hashLowered(bytes) }
        let folded = string.uppercased()
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .decomposedStringWithCompatibilityMapping
        scratch.bytes = Array(folded.utf8)
        let count = removeIgnorables(&scratch.bytes, scratch.bytes.count)
        let result = scratch.bytes
        return hashLowered(result.span.bytes.extracting(0..<count))
    }

    /// Whether names are folded in place (``hashInPlace(_:scratch:)``).
    package static var foldsInPlace: Bool { false }

    /// Linux has no in-place fold: the copying one always.
    static func hashInPlace(_ bytes: RawSpan, scratch: Scratch) -> UInt64? {
        nil
    }
    #else
    package static var foldsInPlace: Bool { true }

    /// The name's own string made from its bytes, then copied into the scratch's mutable string and folded there: one
    /// allocation per name. For names past ``externalNameLimit``.
    static func hashCopying(_ bytes: RawSpan, scratch: Scratch) -> UInt64 {
        let utf8 = CFStringBuiltInEncodings.UTF8.rawValue
        let mutable: CFMutableString
        if let string = scratch.string {
            mutable = string
        } else {
            guard let made = CFStringCreateMutable(nil, 0) else { return hashLowered(bytes) }
            scratch.string = made
            mutable = made
        }
        let folded: Bool = bytes.withUnsafeBytes { buffer in
            // Unsafe: the span's bytes to Core Foundation without a copy. Safe: valid inside `withUnsafeBytes`, and
            // the string (`kCFAllocatorNull`: it frees nothing) is used only inside it, copied into `mutable`.
            guard let base = buffer.baseAddress,
                  let string = unsafe CFStringCreateWithBytesNoCopy(nil, base.assumingMemoryBound(to: UInt8.self), buffer.count, utf8, false, kCFAllocatorNull)
            else { return false } // Not UTF-8: the bytes as they are.
            CFStringReplaceAll(mutable, string)
            return true
        }
        guard folded else { return hashLowered(bytes) }
        // Uppercase first: Core Foundation's case-insensitive folding lowercases, and APFS folds fully (U+0345 and Ι,
        // U+1C80 and В, ᾀ and ἈΙ are one name there; lowercase alone keeps them apart). Then lowercase, diacritics,
        // and width.
        CFStringUppercase(mutable, nil)
        CFStringFold(mutable, CFStringCompareFlags([.compareCaseInsensitive, .compareDiacriticInsensitive, .compareWidthInsensitive]), nil)
        CFStringNormalize(mutable, .KD)
        let range = CFRange(location: 0, length: CFStringGetLength(mutable))
        var used: CFIndex = 0
        // Unsafe: `CFStringGetBytes` measuring (no buffer) into a local. Safe: `nil` and 0 for the buffer.
        _ = unsafe CFStringGetBytes(mutable, range, utf8, 0, false, nil, 0, &used)
        if scratch.bytes.count < used { scratch.bytes = [UInt8](repeating: 0, count: max(used, 2 * scratch.bytes.count)) }
        // Unsafe: the bytes into the scratch. Safe: at least `used` bytes of room (above), valid inside the closure.
        _ = scratch.bytes.withUnsafeMutableBufferPointer { unsafe CFStringGetBytes(mutable, range, utf8, 0, false, $0.baseAddress, used, nil) }
        let count = removeIgnorables(&scratch.bytes, used)
        let result = scratch.bytes
        return hashLowered(result.span.bytes.extracting(0..<count))
    }

    /// ``hashUnicode(_:scratch:)`` without an allocation: the name transcoded into the scratch's UTF-16 buffer, which one
    /// mutable string folds in place (`CFStringCreateWithBytesNoCopy` made a string object per name: 2,000 mallocs a
    /// 2,000-name extraction). Invalid UTF-8 hashes as it is, as there. `nil` if Core Foundation can't make the string,
    /// or moved it out of the buffer (then the caller takes the copying path, and the next name a fresh string).
    static func hashInPlace(_ bytes: RawSpan, scratch: Scratch) -> UInt64? {
        let capacity = externalCapacity
        // Unsafe: the scratch's buffer, allocated once with `capacity` units, freed with the scratch.
        let characters: UnsafeMutablePointer<UniChar>
        if let made = unsafe scratch.characters {
            unsafe characters = made
        } else {
            unsafe characters = UnsafeMutablePointer<UniChar>.allocate(capacity: capacity)
            unsafe scratch.characters = characters
        }
        let mutable: CFMutableString
        if let string = scratch.external {
            mutable = string
        } else {
            // Unsafe: the buffer to Core Foundation, which neither frees nor outlives it (`kCFAllocatorNull`; the string
            // goes with the scratch).
            guard let made = unsafe CFStringCreateMutableWithExternalCharactersNoCopy(nil, characters, 0, capacity, kCFAllocatorNull) else {
                return nil
            }
            scratch.external = made
            mutable = made
        }
        // UTF-8 to UTF-16 in the buffer: at most one unit per byte (the name is at most `externalNameLimit` bytes).
        var count = 0
        let invalid = bytes.withUnsafeBytes { buffer in
            // Unsafe: each unit stored below `count`, which stays under the byte count, so within `capacity`.
            unsafe transcode(buffer.makeIterator(), from: UTF8.self, to: UTF16.self, stoppingOnError: true) { unit in
                unsafe characters[count] = unit
                count += 1
            }
        }
        if invalid { return hashLowered(bytes) } // Not UTF-8: the bytes as they are.
        // Unsafe: `count` units of the buffer, `capacity` long, as the string's contents.
        unsafe CFStringSetExternalCharactersNoCopy(mutable, characters, count, capacity)
        CFStringUppercase(mutable, nil)
        CFStringFold(mutable, CFStringCompareFlags([.compareCaseInsensitive, .compareDiacriticInsensitive, .compareWidthInsensitive]), nil)
        CFStringNormalize(mutable, .KD)
        // Still in the buffer? (Always, within the bound; if not, Core Foundation copied it: a new string next time.)
        guard unsafe CFStringGetCharactersPtr(mutable) == UnsafePointer(characters) else {
            scratch.external = nil
            return nil
        }
        let utf8 = CFStringBuiltInEncodings.UTF8.rawValue
        let range = CFRange(location: 0, length: CFStringGetLength(mutable))
        var used: CFIndex = 0
        // Unsafe: `CFStringGetBytes` measuring (no buffer) into a local. Safe: `nil` and 0 for the buffer.
        _ = unsafe CFStringGetBytes(mutable, range, utf8, 0, false, nil, 0, &used)
        if scratch.bytes.count < used { scratch.bytes = [UInt8](repeating: 0, count: max(used, 2 * scratch.bytes.count)) }
        // Unsafe: the bytes into the scratch. Safe: at least `used` bytes of room (above), valid inside the closure.
        _ = scratch.bytes.withUnsafeMutableBufferPointer { unsafe CFStringGetBytes(mutable, range, utf8, 0, false, $0.baseAddress, used, nil) }
        let folded = removeIgnorables(&scratch.bytes, used)
        let result = scratch.bytes
        return hashLowered(result.span.bytes.extracting(0..<folded))
    }
    #endif

    /// Removes, in place, the characters HFS+ ignores in names (U+200C–200F, U+202A–202E, U+206A–206F, U+FEFF: `x‍y` and
    /// `xy` are one name there) from the first `count` UTF-8 bytes: the new count.
    static func removeIgnorables(_ bytes: inout [UInt8], _ count: Int) -> Int {
        var read = 0, write = 0
        while read < count {
            if read + 2 < count {
                let first = bytes[read], second = bytes[read + 1], third = bytes[read + 2]
                let ignorable = (first == 0xE2 && second == 0x80 && ((0x8C...0x8F).contains(third) || (0xAA...0xAE).contains(third)))
                    || (first == 0xE2 && second == 0x81 && (0xAA...0xAF).contains(third))
                    || (first == 0xEF && second == 0xBB && third == 0xBF)
                if ignorable {
                    read += 3
                    continue
                }
            }
            bytes[write] = bytes[read]
            write += 1
            read += 1
        }
        return write
    }
}

// MARK: - The claims

/// What claimed a path.
enum ClaimKind: UInt8 {
    case directory, file, largeFile, symbolicLink, hardLink, special
    /// Nothing: the entry that replaced this claim's failed to be made (its create), or a reserved link never got a
    /// target. Passed over by lookups, so a later entry there is neither dropped nor counted as replacing again.
    case vacant
    /// An entry dropped or refused as a duplicate (or beneath one): passed over too, but found by a tar link by path
    /// naming it, which goes with it rather than failing at `linkat`.
    case dropped
}

/// A planned path, under the generous fold: what the planner needs to confirm a candidate (the path itself, in the
/// planner's arena) and to drop, supersede, or strike its entry.
struct Claim {
    static var listed: UInt8 { 1 }
    static var linked: UInt8 { 2 }
    static var quarantined: UInt8 { 4 }
    /// A file whose source writes its resource fork (``Planner/file(_:size:contents:metadata:storage:attachments:extendedAttributes:hardLinked:resourceForkSize:tag:)``):
    /// a fork in attachments given for it by path is passed over.
    static var forked: UInt8 { 8 }

    var hash: UInt64
    /// The path in the planner's arena, NUL-terminated.
    var start: Int
    /// Its modification time, if it has one (``Planner/claim(at:)``): seconds, and nanoseconds (`UInt32.max`: none).
    var seconds: Int64 = 0
    var nanoseconds = UInt32.max
    var count: UInt16
    var kind: ClaimKind
    /// ``listed`` (a directory an entry listed, not only a parent), ``linked`` (a file other names link to),
    /// ``quarantined`` (a directory the planner made and quarantined at once: the directory pass doesn't again),
    /// ``forked`` (a file whose source writes its resource fork).
    var flags: UInt8 = 0
    /// A file's job sequence number; a link's, hard link's, or special file's record; a listed directory's fix (or
    /// -1).
    var index: Int32
    /// A file's deferred record, or -1.
    var deferred: Int32 = -1
    /// The newest attachments-by-path record for it (each record names the one before), or -1.
    var attachments: Int32 = -1
    /// What a file sets aside before it's made (an index in the planner's `asides`, or -1), passed on to its
    /// replacement if it's superseded.
    var aside: Int32 = -1

    init(hash: UInt64, start: Int, count: Int, kind: ClaimKind, index: Int) {
        self.hash = hash
        self.start = start
        self.count = UInt16(truncatingIfNeeded: count)
        self.kind = kind
        self.index = Int32(truncatingIfNeeded: index)
    }

    var modification: Timestamp? {
        get { nanoseconds == .max ? nil : Timestamp(seconds: seconds, nanoseconds: nanoseconds) }
        set {
            seconds = newValue?.seconds ?? 0
            nanoseconds = newValue?.nanoseconds ?? .max
        }
    }
}

/// An earlier item that a later entry sets aside before it's made (``DuplicatePolicy/keepLast``): moved into the probe
/// directory through its own spelling (exFAT and FAT find a name only through the spelling that made it, not through
/// another they fold together with it), then removed, or kept under a hidden name for the links to it.
struct PendingAside {
    /// The earlier item's job: its sequence number in ``JobStates``.
    var after: Int
    /// The hidden name (`hN`) it's kept under, or -1: removed.
    var hide: Int
    /// Its path in the planner's arena (NUL-terminated), and the path's length.
    var path: Int
    var count: Int
}

/// The claims, open-addressed by their hash: no allocation per lookup or insertion but the tables' doubling.
struct ClaimTable: ~Copyable {
    private(set) var claims: [Claim] = []
    /// Indices into `claims`, plus one; 0 is empty. A power of two, at most half full (empty until the first claim).
    private var slots: [Int32] = []

    init() {}

    subscript(index: Int) -> Claim {
        get { claims[index] }
        set { claims[index] = newValue }
    }

    /// Where the claims with hash `hash` start: pass it to ``next(_:_:)``.
    @inline(__always)
    func cursor(_ hash: UInt64) -> Int {
        slots.isEmpty ? -1 : Int(truncatingIfNeeded: hash) & (slots.count - 1)
    }

    /// The next claim with hash `hash` from `cursor`, or `nil`.
    @inline(__always)
    func next(_ hash: UInt64, _ cursor: inout Int) -> Int? {
        guard cursor >= 0 else { return nil }
        let mask = slots.count - 1
        while slots[cursor] != 0 {
            let index = Int(slots[cursor]) - 1
            cursor = (cursor + 1) & mask
            if claims[index].hash == hash { return index }
        }
        cursor = -1
        return nil
    }

    /// Adds a claim: its index.
    @discardableResult
    mutating func insert(_ claim: Claim) -> Int {
        if (claims.count + 1) * 2 > slots.count { grow() }
        claims.append(claim)
        place(claims.count - 1)
        return claims.count - 1
    }

    private mutating func place(_ index: Int) {
        let mask = slots.count - 1
        var slot = Int(truncatingIfNeeded: claims[index].hash) & mask
        while slots[slot] != 0 {
            slot = (slot + 1) & mask
        }
        slots[slot] = Int32(index + 1)
    }

    private mutating func grow() {
        if claims.isEmpty { claims.reserveCapacity(512) }
        slots = Array(repeating: 0, count: max(1 << 10, slots.count * 2))
        for index in claims.indices {
            place(index)
        }
    }
}

// MARK: - The probe directory

/// The extraction's private directory in the destination: names are probed in its `n` subdirectory, replaced items set
/// aside in it (`rN`, then removed), and items other names link to kept in it (`hN`) until their links are made. Named
/// like a staging directory (`.probe.partial-…`), so a sweep removes one a crash leaves; made on the first need and
/// removed before the directories' metadata is set (so the destination's times stay the archive's).
@safe
final class ProbeDirectory: @unchecked Sendable {
    // Unchecked: made by the planner before it pushes any job that uses it (the queue's lock orders that before a
    // writer's read), and removed after the writers.
    /// Its name in the destination.
    private(set) var name: [UInt8] = []
    /// It, open (-1 until made).
    private(set) var descriptor: Int32 = -1
    /// Its `n` subdirectory, open (the planner's alone).
    private var names: Int32 = -1

    /// It, made if it isn't there yet. Its failures name the destination (the probe directory is Disk's own), a full
    /// exFAT or FAT volume's `EINVAL` reported as full; a directory made but not opened is removed again.
    func make(in destination: Destination) throws(DiskError) -> Int32 {
        if descriptor >= 0 { return descriptor }
        for _ in 0..<64 {
            let candidate = StagingName.make(base: "probe", kind: StagingName.partial)
            // Unsafe (the calls below): `CString.with`'s NUL-terminated copy of the name to `mkdirat`, `openat`,
            // `VolumeSpace.code`, and `unlinkat`. Safe: valid inside each body, which the call returns within.
            if unsafe CString.with(candidate.span.bytes, { unsafe Sys.mkdirat(destination.root, $0, 0o700) }) != 0 {
                if errno == EEXIST { continue }
                let code = unsafe CString.with(candidate.span.bytes) { unsafe VolumeSpace.code(errno, directory: destination.root, name: $0) }
                throw .system("mkdir", path: destination.path.string, code: code)
            }
            let opened = unsafe CString.with(candidate.span.bytes) { unsafe Sys.openat(destination.root, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard opened >= 0 else {
                let code = errno
                _ = unsafe CString.with(candidate.span.bytes) { unsafe Sys.unlinkat(destination.root, $0, AT_REMOVEDIR) }
                throw .system("open", path: destination.path.string, code: code)
            }
            name = candidate
            descriptor = opened
            return opened
        }
        throw .exists(destination.path.string)
    }

    /// Its `n` subdirectory, made if it isn't there yet.
    private func namesDirectory(in destination: Destination) throws(DiskError) -> Int32 {
        if names >= 0 { return names }
        let probe = try make(in: destination)
        // Unsafe (the calls below): string literals' C strings to `mkdirat`, `VolumeSpace.code`, and `openat`. Safe:
        // valid for the calls.
        if unsafe Sys.mkdirat(probe, "n", 0o700) != 0, errno != EEXIST {
            throw .system("mkdir", path: destination.path.string, code: unsafe VolumeSpace.code(errno, directory: probe, name: "n"))
        }
        let opened = unsafe Sys.openat(probe, "n", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw .system("open", path: destination.path.string, code: errno) }
        names = opened
        return opened
    }

    /// Whether a probe create's `code` says only that the volume can't hold the name (invalid there, or too long):
    /// such a name is one with nothing, and its entry fails on its own create. Anything else (a full volume, an I/O
    /// error) is the probe's failure.
    private static func refusesName(_ code: Int32) -> Bool {
        code == EINVAL || code == EILSEQ || code == ENAMETOOLONG
    }

    /// Whether the volume treats `first` and `second` (names, not paths) as one: `first` is created exclusively, then
    /// `second`; `EEXIST` for the second means one name. Both are removed, each through the spelling that made it
    /// (exFAT unlinks only that way). A name the volume can't hold isn't one with anything; any other failure throws
    /// (naming the destination: a full volume says so).
    func collide(_ first: UnsafePointer<CChar>, _ second: UnsafePointer<CChar>, in destination: Destination) throws(DiskError) -> Bool {
        // Unsafe: both names on to `collide(_:_:names:destination:)`. Safe: the caller's, valid for the call.
        try unsafe Self.collide(first, second, names: namesDirectory(in: destination), destination: destination)
    }

    /// ``collide(_:_:in:)`` for names in a directory on another volume than the destination's (a mount point inside
    /// it): in a probe directory made for the call in `directory` (on that volume), removed after.
    static func collide(_ first: UnsafePointer<CChar>, _ second: UnsafePointer<CChar>, onVolumeOf directory: Int32, destination: Destination) throws(DiskError) -> Bool {
        // The caller's contract: both NUL-terminated, valid for the call; `directory` open.
        for _ in 0..<64 {
            let candidate = StagingName.make(base: "probe", kind: StagingName.partial)
            // Unsafe (the calls below): `CString.with`'s NUL-terminated copy of the name to `mkdirat`, `openat`, and
            // `unlinkat`; `first` and `second` on to `collide`. Safe: each valid for its call.
            if unsafe CString.with(candidate.span.bytes, { unsafe Sys.mkdirat(directory, $0, 0o700) }) != 0 {
                if errno == EEXIST { continue }
                throw .system("mkdir", path: destination.path.string, code: errno)
            }
            defer { _ = unsafe CString.with(candidate.span.bytes) { unsafe Sys.unlinkat(directory, $0, AT_REMOVEDIR) } }
            let names = unsafe CString.with(candidate.span.bytes) { unsafe Sys.openat(directory, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard names >= 0 else { throw .system("open", path: destination.path.string, code: errno) }
            defer { Sys.close(names) }
            return try unsafe collide(first, second, names: names, destination: destination)
        }
        throw .exists(destination.path.string)
    }

    /// The probe itself, in `names`.
    private static func collide(_ first: UnsafePointer<CChar>, _ second: UnsafePointer<CChar>, names: Int32, destination: Destination) throws(DiskError) -> Bool {
        // The caller's contract: both NUL-terminated, valid for the call.
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        // Unsafe (the calls below): `first` and `second` to `openat`, `unlinkat`, and `VolumeSpace.code`. Safe: as
        // above; read only during each call.
        var made = unsafe Sys.openat(names, first, flags, 0o600)
        if made < 0, errno == EEXIST {
            // Left by a probe that failed partway: removed, then made again.
            _ = unsafe Sys.unlinkat(names, first, 0)
            made = unsafe Sys.openat(names, first, flags, 0o600)
        }
        guard made >= 0 else {
            let code = unsafe VolumeSpace.code(errno, directory: names, name: first)
            if Self.refusesName(code) { return false }
            throw .system("create", path: destination.path.string, code: code)
        }
        Sys.close(made)
        let other = unsafe Sys.openat(names, second, flags, 0o600)
        let code = other < 0 ? unsafe VolumeSpace.code(errno, directory: names, name: second) : 0
        if other >= 0 {
            Sys.close(other)
            _ = unsafe Sys.unlinkat(names, second, 0)
        }
        _ = unsafe Sys.unlinkat(names, first, 0)
        if other >= 0 || Self.refusesName(code) { return false }
        if code == EEXIST { return true }
        throw .system("create", path: destination.path.string, code: code)
    }

    /// Hidden names given out (`h0`, `h1`, …).
    private(set) var hiddenCount = 0

    /// The next hidden name's number (the planner's).
    func nextHidden() -> Int {
        hiddenCount += 1
        return hiddenCount - 1
    }

    /// Closes it and removes it with what it holds (hidden items, after their links are made). Safe to call again.
    ///
    /// A hidden item shares its inode with the links made from it, and may be locked by then (its deferred flags): its
    /// name is unlinked with the locking flags lifted through a descriptor and put back on the inode after, so the
    /// links keep them (a tree removal would clear them for good).
    func remove(from destination: Destination) {
        if names >= 0 {
            Sys.close(names)
            names = -1
        }
        guard descriptor >= 0 else { return }
        for number in 0..<hiddenCount {
            // Unsafe: the name's C string. Safe: `withName`'s, valid inside the body, where every call reads it.
            unsafe Self.withName(0x68, number) { hidden in
                // Unsafe (the calls below): `hidden` to `unlinkat` and `openat`. Safe: as above.
                if unsafe Sys.unlinkat(descriptor, hidden, 0) == 0 || (errno != EPERM && errno != EACCES) { return }
                let file = unsafe Sys.openat(descriptor, hidden, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard file >= 0 else { return }
                defer { Sys.close(file) }
                var info = stat()
                guard Sys.fstat(file, &info) == 0 else { return }
                let locks = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
                let locked = info.st_flags & locks != 0
                if locked { guard Sys.fchflags(file, info.st_flags & ~locks) == 0 else { return } }
                defer { if locked { _ = Sys.fchflags(file, info.st_flags) } }
                if unsafe Sys.unlinkat(descriptor, hidden, 0) == 0 || (errno != EPERM && errno != EACCES) { return }
                #if canImport(Darwin)
                // A deny-delete ACL (the item's deferred record gave it one): lifted the same way, and put back.
                // Unsafe (the ACL calls): `acl_get_fd_np`, `acl_init`, and `acl_free` on ACLs this closure owns. Safe:
                // each freed once, after its last use.
                guard let acl = unsafe acl_get_fd_np(file, ACL_TYPE_EXTENDED) else { return }
                defer { _ = unsafe acl_free(UnsafeMutableRawPointer(acl)) }
                guard let empty = unsafe acl_init(0) else { return }
                defer { _ = unsafe acl_free(UnsafeMutableRawPointer(empty)) }
                guard unsafe Sys.aclSet(file, empty) == 0 else { return }
                _ = unsafe Sys.unlinkat(descriptor, hidden, 0)
                _ = unsafe Sys.aclSet(file, acl)
                #endif
            }
        }
        Sys.close(descriptor)
        descriptor = -1
        TreeRemoval.remove(name: name, in: destination.root)
    }

    /// `prefix` and a decimal number, NUL-terminated, to `body`: an item's name in it (`h12`, `r7`).
    static func withName<R, E: Error>(_ prefix: UInt8, _ number: Int, _ body: (UnsafePointer<CChar>) throws(E) -> R) throws(E) -> R {
        var digits = InlineArray<24, UInt8>(repeating: 0)
        digits[0] = prefix
        var value = max(0, number)
        var count = 0
        repeat {
            digits[1 + count] = UInt8(truncatingIfNeeded: 0x30 + value % 10)
            value /= 10
            count += 1
        } while value > 0
        // Reversed in place: most significant first.
        var low = 1, high = count
        while low < high {
            let byte = digits[low]
            digits[low] = digits[high]
            digits[high] = byte
            low += 1
            high -= 1
        }
        var span = digits.mutableSpan
        return try span.withUnsafeMutableBytes { buffer throws(E) -> R in
            // Unsafe: the buffer as a C string. Safe: a prefix byte, at most 20 digits, and the zeros after them (a
            // NUL), valid inside this closure, which `body` returns within.
            try unsafe body(buffer.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
    }
}

// MARK: - Confirming and setting aside

extension Destination {
    /// Whether the volume treats the paths `earlier` (`earlierCount` bytes) and `current` (`count`), each
    /// NUL-terminated, as one item: the same parent directory (by inode, when their bytes differ), and names that collide
    /// (``ProbeDirectory/collide(_:_:in:)``, when their bytes differ).
    func sameItem(_ earlier: UnsafePointer<CChar>, count earlierCount: Int, _ current: UnsafePointer<CChar>, count: Int, probe: ProbeDirectory) throws(DiskError) -> Bool {
        // The caller's contract: both NUL-terminated after their counts, valid for the call.
        // Unsafe (the next two): both paths to `lastSlash`. Safe: as above; it reads their `count` bytes.
        let earlierSlash = unsafe Self.lastSlash(earlier, earlierCount)
        let currentSlash = unsafe Self.lastSlash(current, count)
        if earlierSlash < 0 || currentSlash < 0 {
            // One at the top, one below: different directories (a subdirectory isn't the destination).
            guard earlierSlash < 0, currentSlash < 0 else { return false }
        } else if unsafe earlierSlash != currentSlash || memcmp(earlier, current, earlierSlash) != 0 {
            // Unsafe: the parents' first bytes to `parentIdentity`. Safe: within each path (the slash's offset).
            guard let first = unsafe parentIdentity(earlier, earlierSlash), let second = unsafe parentIdentity(current, currentSlash),
                  first == second
            else { return false }
        }
        // Unsafe: the names after the slashes. Safe: each within its path or at its NUL: NUL-terminated.
        let earlierName = unsafe earlier + (earlierSlash + 1)
        let currentName = unsafe current + (currentSlash + 1)
        // Unsafe: both names to `strcmp`. Safe: NUL-terminated (above).
        if unsafe strcmp(earlierName, currentName) == 0 { return true }
        // The names are confirmed on their parent's volume: the probe directory is on the destination's, so a parent on
        // another (a mount point inside the destination) gets a probe directory of its own there.
        // Unsafe: the parent's NUL-terminated copy (its first `currentSlash` bytes of `current`) to `openat`. Safe:
        // within the path, valid inside the body.
        let parent = currentSlash > 0
            ? unsafe CString.with(UnsafeRawPointer(current), count: currentSlash) { unsafe Sys.openat(root, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | openBeneath) }
            : Sys.duplicate(root)
        guard parent >= 0 else { return false }
        defer { Sys.close(parent) }
        var here = stat(), top = stat()
        guard Sys.fstat(parent, &here) == 0, Sys.fstat(root, &top) == 0 else { return false }
        // Unsafe (both): the names to `collide`. Safe: as above.
        if here.st_dev != top.st_dev { return try unsafe ProbeDirectory.collide(earlierName, currentName, onVolumeOf: parent, destination: self) }
        return try unsafe probe.collide(earlierName, currentName, in: self)
    }

    /// The last `/` in `path`'s `count` bytes, or -1.
    private static func lastSlash(_ path: UnsafePointer<CChar>, _ count: Int) -> Int {
        var slash = count - 1
        // Unsafe: reads byte `slash`. Safe: `0 <= slash < count`, within the caller's path.
        while slash >= 0, unsafe path[slash] != 0x2F {
            slash -= 1
        }
        return slash
    }

    /// The directory at `path`'s first `count` bytes: its device and inode, or `nil` if it can't be read.
    private func parentIdentity(_ path: UnsafePointer<CChar>, _ count: Int) -> (device: dev_t, inode: ino_t)? {
        var info = stat()
        // Unsafe: the prefix's NUL-terminated copy to `fstatat`, which fills `info`. Safe: `count` bytes of the
        // caller's path, copied; `info` is a local.
        let result = unsafe CString.with(UnsafeRawPointer(path), count: count) { unsafe Sys.fstatat(root, $0, &info, AT_SYMLINK_NOFOLLOW_ANY | atBeneath) }
        guard result == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return (info.st_dev, info.st_ino)
    }

    /// Moves the item at `name` in `directory` (the extraction's own earlier item, reached through the spelling that
    /// made it: exFAT finds a case-folded name, and FAT a decomposed one, only through that spelling, though a create
    /// through the other fails with `EEXIST`) into the probe directory as `rN` and removes it there, or keeps it as
    /// `hN` (`hidden`: other names link to it). Nothing there is fine (the earlier item failed). Locking flags are
    /// cleared for the rename.
    func setAside(_ directory: Int32, _ name: UnsafePointer<CChar>, sequence: Int, hidden: Int, probe: ProbeDirectory, path: PathRef) throws(DiskError) {
        // The caller's contract: `name` NUL-terminated, valid for the call.
        let into = try probe.make(in: self)
        // Unsafe: the closure's pointers (below). Safe: as each call says.
        try unsafe ProbeDirectory.withName(hidden >= 0 ? 0x68 : 0x72, hidden >= 0 ? hidden : sequence) { aside throws(DiskError) in
            let flags = UInt32(RENAME_NOFOLLOW_ANY) | (atBeneath != 0 ? UInt32(RENAME_RESOLVE_BENEATH) : 0)
            // Unsafe (each rename and unlink below): `name` and `aside` to `renameatx`, `aside` to `unlinkat`. Safe:
            // both NUL-terminated, valid for the calls.
            var result = unsafe Sys.renameatx(directory, name, into, aside, flags)
            if result != 0, errno == EPERM {
                // A locked earlier item (`uchg`, `uappnd`): its flags cleared, then moved.
                var unlock = AttributeList(times: EntryTimes(), owner: nil, mode: nil, flags: 0)
                _ = unsafe unlock.apply(directory, name)
                result = unsafe Sys.renameatx(directory, name, into, aside, flags)
            }
            if result != 0, errno == ENOENT { return }
            if result != 0, errno == EXDEV, hidden < 0 {
                // On another volume (a mount point inside the destination): removed where it is, through its own
                // spelling (its locking flags cleared if they stop that).
                var removed = unsafe unlinkItem(directory, name, flags: AT_SYMLINK_NOFOLLOW_ANY | atBeneath)
                if removed != 0, errno == EPERM {
                    var unlock = AttributeList(times: EntryTimes(), owner: nil, mode: nil, flags: 0)
                    _ = unsafe unlock.apply(directory, name)
                    removed = unsafe unlinkItem(directory, name, flags: AT_SYMLINK_NOFOLLOW_ANY | atBeneath)
                }
                if removed == 0 || errno == ENOENT { return }
                throw .system("unlink", path: path, code: errno)
            }
            guard result == 0 else { throw .system("rename", path: path, code: errno) }
            if hidden < 0, unsafe Sys.unlinkat(into, aside, 0) != 0 { throw .system("unlink", path: path, code: errno) }
        }
    }
}
