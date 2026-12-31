internal import Bytes
internal import BytesAsync
internal import Disk
internal import Dispatch
internal import FileBytes
internal import Synchronization

// A multi-volume archive's volumes, found from any of them (unrar 7.3.2's `pathfn.cpp` and `volume.cpp`):
//
// - New numbering (RAR 3 and later's default, always RAR5's): `name.part1.rar`, `name.part01.rar`, …, the number the
//   first digit run after the name's last dot that has a dot before it (`GetVolNumPos`), incremented with carries.
// - Old numbering: `name.rar`, `name.r00` … `name.r99`, `name.s00`, ….
//
// A later volume names its number in its main header: the first is found by setting the number to 1 (new) or the
// extension to `rar` (old), then any `name.*` whose headers say it's a first volume (a `.exe` self-extractor). Each
// next volume is the new name if it's there and is the set's, else the old one. A volume is the set's when it's RAR5,
// a volume, has the next number, the same solid flag and header encryption, and continues the file split across it.

/// A volume of a set, opened: its mapping and its headers.
struct OpenedVolume {
    let path: FilePath
    let file: MappedFile
    let headers: VolumeHeaders
    /// Encrypted headers decrypted (``HeaderCrypt``): the shadow they're in, and how they were read (to read them again).
    var shadow: RawStorage?
    var keys: HeaderKeys?

    /// The bytes headers are read from: the shadow for encrypted headers.
    var headerBytes: HeaderBytes { HeaderBytes(file: file, shadow: shadow) }

    /// A header's name, from this volume's bytes.
    func name(of header: FileHeader) -> [UInt8] {
        [UInt8](copying: headerBytes.bytes.extracting(header.name))
    }
}

enum VolumeNames {
    /// unrar's `GetVolNumPos`: the last digit of the volume number in a file name (0 if there's none).
    static func numberPosition(_ name: [UInt8]) -> Int {
        guard !name.isEmpty else { return 0 }
        var position = name.count - 1
        while !name[position].isASCIIDigit, position > 0 {
            position -= 1
        }
        var number = position
        while name[number].isASCIIDigit, number > 0 {
            number -= 1
        }
        while number > 0, name[number] != UInt8(ascii: ".") {
            if name[number].isASCIIDigit {
                if let dot = name.firstIndex(of: UInt8(ascii: ".")), dot < number { position = number }
                break
            }
            number -= 1
        }
        return position
    }

    /// The index of the extension's dot (unrar's `GetExtPos`), or `nil`.
    static func extensionDot(_ name: [UInt8]) -> Int? {
        name.lastIndex(of: UInt8(ascii: "."))
    }

    /// Whether the extension is old numbering's `rNN`, `sNN`, … (any letter then two digits, but `rar`).
    static func isOldNumbered(_ name: [UInt8]) -> Bool {
        guard let dot = extensionDot(name), name.count - dot == 4 else { return false }
        let letter = name[dot + 1] | 0x20
        return letter >= UInt8(ascii: "a") && letter <= UInt8(ascii: "z") && name[dot + 2].isASCIIDigit && name[dot + 3].isASCIIDigit
    }

    /// The first volume's name in new numbering (unrar's `VolNameToFirstName`): the number's rightmost digit 1, the
    /// others 0, written over the name. `false`, the name unchanged, when it has no number.
    static func makeFirstNew(_ name: inout [UInt8]) -> Bool {
        setNumber(&name, lastDigit: UInt8(ascii: "1"))
    }

    /// The volume number's digits all 0 (`name.000.rar`), as some tools number sets from 0; `false`, the name unchanged,
    /// when it has no number.
    static func makeZeroNew(_ name: inout [UInt8]) -> Bool {
        setNumber(&name, lastDigit: UInt8(ascii: "0"))
    }

    /// Sets the volume number's digits to 0 and its rightmost to `lastDigit`; `false` when the name has no number.
    private static func setNumber(_ name: inout [UInt8], lastDigit: UInt8) -> Bool {
        var position = numberPosition(name)
        guard position > 0, name[position].isASCIIDigit else { return false }
        var digit = lastDigit
        while position > 0, name[position].isASCIIDigit {
            name[position] = digit
            digit = UInt8(ascii: "0")
            position -= 1
        }
        return true
    }

    /// The first volume's name in old numbering: the extension `rar`.
    static func makeFirstOld(_ name: inout [UInt8]) {
        if let dot = extensionDot(name) { name.removeSubrange(dot...) }
        name.append(contentsOf: ".rar".utf8)
    }

    /// A name as unrar's `NextVolumeName` starts from: `.rar` added when there's no extension, and a self-extractor's
    /// `.exe` or `.sfx` (or an empty extension) made `.rar`.
    private static func makeVolumeExtension(_ name: inout [UInt8]) {
        guard let dot = extensionDot(name) else {
            name.append(contentsOf: ".rar".utf8)
            return
        }
        let ext = name[(dot + 1)...]
        // Letters in either case: a byte with 0x20 set is a lowercase letter only for that letter.
        guard ext.isEmpty || ext.lazy.map({ $0 | 0x20 }).elementsEqual("exe".utf8) || ext.lazy.map({ $0 | 0x20 }).elementsEqual("sfx".utf8) else { return }
        name.removeSubrange((dot + 1)...)
        name.append(contentsOf: "rar".utf8)
    }

    /// The next volume's name in new numbering (unrar's `NextVolumeName`): the number incremented, a digit inserted on
    /// a carry past its first, written over the name. `false` when it has no number.
    static func makeNextNew(_ name: inout [UInt8]) -> Bool {
        makeVolumeExtension(&name)
        var position = numberPosition(name)
        guard position > 0, name[position].isASCIIDigit else { return false }
        while true {
            name[position] += 1
            guard name[position] == UInt8(ascii: "9") + 1 else { break }
            name[position] = UInt8(ascii: "0")
            if position == 0 { break }
            position -= 1
            if !name[position].isASCIIDigit {
                name.insert(UInt8(ascii: "1"), at: position + 1)
                break
            }
        }
        return true
    }

    /// The set a name shows it belongs to, from the name alone (no headers): new numbering's `name.partN.rar` (`part`
    /// and the `.rar` in any case), or old numbering's `name.rar` and `name.r00` … `name.z99`. The first volume's name,
    /// the set's name (`name`), and whether it's new numbering, or `nil`. The headers say which numbering a set uses: a name ending `.partN.rar`
    /// is taken as new, as RAR 3 and later write them.
    static func set(of name: [UInt8]) -> (first: [UInt8], name: [UInt8], isNew: Bool)? {
        guard let dot = extensionDot(name), dot > 0 else { return nil }
        let ext = name[(dot + 1)...].map { $0 | 0x20 }
        var first = name
        if ext.elementsEqual("rar".utf8) {
            // `name.partN.rar`: digits, then `part`, then a dot.
            var position = dot
            while position > 0, name[position - 1].isASCIIDigit {
                position -= 1
            }
            let part = Array(".part".utf8)
            if position < dot, position >= part.count,
               name[(position - part.count)..<position].map({ $0 | 0x20 }).elementsEqual(part),
               makeFirstNew(&first) {
                return (first, Array(name[..<(position - part.count)]), true)
            }
            return (name, Array(name[..<dot]), false)
        }
        // Old numbering: a letter from `r` to `z` and two digits.
        guard ext.count == 3, ext[0] >= UInt8(ascii: "r"), ext[0] <= UInt8(ascii: "z"), ext[1].isASCIIDigit, ext[2].isASCIIDigit else { return nil }
        makeFirstOld(&first)
        return (first, Array(name[..<dot]), false)
    }

    /// The next volume's name in old numbering: `rar` → `r00`, `r99` → `s00`, ….
    static func makeNextOld(_ name: inout [UInt8]) {
        makeVolumeExtension(&name)
        guard let dot = extensionDot(name), name.count - dot >= 4, name[dot + 2].isASCIIDigit, name[dot + 3].isASCIIDigit else {
            // The extension's first letter kept, its digits 00 (`.rar` → `.r00`).
            if let dot = extensionDot(name), dot + 1 < name.count { name.removeSubrange((dot + 2)...) }
            name.append(contentsOf: "00".utf8)
            return
        }
        var position = name.count - 1
        while true {
            name[position] += 1
            guard name[position] == UInt8(ascii: "9") + 1 else { break }
            if position == 0 || name[position - 1] == UInt8(ascii: ".") {
                name[position] = UInt8(ascii: "a")
                break
            }
            name[position] = UInt8(ascii: "0")
            position -= 1
        }
    }
}

/// Finds and opens every volume of a set.
enum VolumeSet {
    /// The most volumes a set may have: names run out long before (old numbering's last is `z99`).
    static let maximumVolumes = 100_000

    /// Maps and parses the volume at `path`.
    static func open(_ path: FilePath, index: Int, keys: HeaderKeys? = nil) throws(RarError) -> OpenedVolume {
        try open(rethrowing(as: RarError.init) { () throws(DiskError) in try MappedFile(path: path) }, path: path, index: index, keys: keys)
    }

    /// Parses the volume in `file`, mapped from `path`.
    static func open(_ file: MappedFile, path: FilePath, index: Int, keys: HeaderKeys? = nil) throws(RarError) -> OpenedVolume {
        let headers = try HeaderParser.volume(file.bytes, index: index)
        guard headers.headerEncryption != nil, let keys, keys.password != nil else { return OpenedVolume(path: path, file: file, headers: headers) }
        // Encrypted headers, and a password: read again, decrypted into a shadow of the volume.
        let shadow = RawStorage(byteCount: file.count)
        return try OpenedVolume(path: path, file: file, headers: HeaderParser.decrypted(file, shadow: shadow, from: headers.encryptedFrom, index: index, keys: keys), shadow: shadow, keys: keys)
    }

    /// Every volume of the archive `path` is one of: just it unless it's a volume; else from the first to the last.
    static func volumes(from path: FilePath, keys: HeaderKeys? = nil) throws(RarError) -> [OpenedVolume] {
        let opened = try open(path, index: 0, keys: keys)
        let main = opened.headers.main
        guard main.isVolume, opened.headers.headerEncryption == nil || opened.shadow != nil else { return [opened] }
        var search = VolumeSearch(from: opened, keys: keys)
        let first = main.volumeNumber != 0 ? try search.first() : opened
        var volumes: [OpenedVolume] = []
        volumes.reserveCapacity(search.aheadCount + 1)
        volumes.append(first)
        while continues(volumes[volumes.count - 1]) {
            guard volumes.count < maximumVolumes else { throw .invalidHeader("archive (too many volumes)") }
            try volumes.append(search.next(after: volumes[volumes.count - 1], first: first, number: volumes.count))
        }
        return volumes
    }

    /// Whether another volume follows `volume`: its end header says so, or its last file continues.
    static func continues(_ volume: OpenedVolume) -> Bool {
        if volume.headers.nextVolume { return true }
        return volume.headers.continuing != nil
    }

    /// Whether `volume` is the set's volume `number`, following `previous`.
    static func check(_ volume: OpenedVolume, number: Int, after previous: OpenedVolume, first: OpenedVolume) throws(RarError) {
        let main = volume.headers.main
        // RAR 1.5–4.x volumes state their number only in RAR 3 and later's end blocks: one that doesn't is taken in turn.
        guard main.isVolume, !main.volumeNumberStated || main.volumeNumber == number, main.isSolid == first.headers.main.isSolid else {
            throw .wrongVolume(volume.path.string)
        }
        // Header encryption can't change between volumes.
        guard (volume.headers.headerEncryption == nil) == (first.headers.headerEncryption == nil) else { throw .wrongVolume(volume.path.string) }
        // A file split across the boundary continues, by name; nothing continues otherwise.
        let open = previous.headers.continuing
        let next = volume.headers.continuation
        if let open {
            guard let next, next.isService == open.isService,
                  // The names' ranges index the decrypted headers when they're encrypted.
                  volume.headerBytes.bytes.extracting(next.name).bytesEqual(previous.headerBytes.bytes.extracting(open.name))
            else {
                throw .wrongVolume(volume.path.string)
            }
        } else if next != nil {
            throw .wrongVolume(volume.path.string)
        }
    }
}

extension FileHeader {
    /// A service header (quick open, recovery record, comment) whole in its volume.
    var isUnsplitService: Bool { isService && !splitBefore && !splitAfter }
}

/// The files beside the opened volume, asked for by name: one buffer holds the path, its name written in place (no path
/// or string made per name tried).
struct VolumeSiblings {
    /// The opened volume's directory, up to and including its last `/` (nothing for a relative name), then the name
    /// asked for last and a NUL.
    private var path: [UInt8]
    private let directoryCount: Int
    /// The opened volume's name.
    let openedName: [UInt8]

    init(of opened: FilePath) {
        // Unsafe: the path's C string. Safe: it lives for the call, which copies its bytes.
        var bytes = unsafe opened.withPlatformString { unsafe [UInt8](UnsafeRawBufferPointer(start: $0, count: strlen($0))) }
        directoryCount = (bytes.lastIndex(of: UInt8(ascii: "/")) ?? -1) + 1
        openedName = Array(bytes[directoryCount...])
        // Room for a name with a digit more, or an extension added.
        bytes.reserveCapacity(bytes.count + 8)
        path = bytes
    }

    private mutating func set(_ name: [UInt8]) {
        path.removeSubrange(directoryCount...)
        path.append(contentsOf: name)
        path.append(0)
    }

    /// Whether `name` is a regular file.
    mutating func exists(_ name: [UInt8]) -> Bool {
        set(name)
        var info = stat()
        // Unsafe: `stat` reads a C string and writes `info`. Safe: `path` ends with a NUL and lives for the call; `info`
        // is a local `stat` the call fills.
        return path.withUnsafeBytes { unsafe stat($0.baseAddress!.assumingMemoryBound(to: CChar.self), &info) } == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// The path of `name`.
    mutating func path(of name: [UInt8]) -> FilePath {
        set(name)
        // Unsafe: a C string. Safe: `path` ends with a NUL and lives for the call, which copies it.
        return path.withUnsafeBytes { unsafe FilePath(platformString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
    }

    /// The directory, for listing it (`""` for the current one).
    var directory: String { String(decoding: path[..<directoryCount], as: UTF8.self) }
}

/// Finds a set's volumes from an opened one: the first by name, then each next after the one before.
struct VolumeSearch {
    private let opened: OpenedVolume
    private let keys: HeaderKeys?
    private var siblings: VolumeSiblings
    private var ahead: ParsedAhead
    /// The name of the volume found last, and room for the name tried after it: swapped, never made again.
    private var name: [UInt8]
    private var candidate: [UInt8] = []

    init(from opened: OpenedVolume, keys: HeaderKeys?) {
        self.opened = opened
        self.keys = keys
        siblings = VolumeSiblings(of: opened.path)
        name = siblings.openedName
        name.reserveCapacity(name.count + 8)
        candidate.reserveCapacity(name.count + 8)
        ahead = ParsedAhead(from: opened, keys: keys, siblings: &siblings)
    }

    /// The volumes opened ahead: about as many as the set has.
    var aheadCount: Int { ahead.count }

    /// Opens the volume named ``candidate`` as number `index`: from ``ahead`` if it was opened there (it exists, then:
    /// not asked again), or `nil` if there's no such file.
    private mutating func open(index: Int) throws(RarError) -> OpenedVolume? {
        if let volume = try ahead.take(candidate, index: index) { return volume }
        guard siblings.exists(candidate) else { return nil }
        return try VolumeSet.open(siblings.path(of: candidate), index: index, keys: keys)
    }

    /// The set's first volume, from a later one.
    mutating func first() throws(RarError) -> OpenedVolume {
        // `firstNew`, `zeroNew`, then `firstOld` (no array of candidates: names tried in turn).
        for attempt in 0..<3 {
            candidate.replaceContents(with: siblings.openedName)
            switch attempt {
            case 0:
                guard !VolumeNames.isOldNumbered(candidate), VolumeNames.makeFirstNew(&candidate) else { continue }
            case 1:
                // A set numbered from 0 (`name.000.rar`): its `001` is the second volume (unrar's `VolNameToFirstName`
                // stops at `001`; unrar then reads from the volume it was given rather than the set's first).
                guard !VolumeNames.isOldNumbered(candidate), VolumeNames.makeZeroNew(&candidate) else { continue }
            default:
                VolumeNames.makeFirstOld(&candidate)
            }
            guard let volume = try? open(index: 0), isFirst(volume) else { continue }
            swap(&name, &candidate)
            return volume
        }
        // A first volume with another extension (a self-extractor's `.exe`): any `base.*` that says it's first.
        var expected = siblings.openedName
        if VolumeNames.isOldNumbered(expected) || !VolumeNames.makeFirstNew(&expected) { VolumeNames.makeFirstOld(&expected) }
        let base = VolumeNames.extensionDot(expected).map { expected[..<$0] } ?? expected[...]
        let prefix = base + [UInt8(ascii: ".")]
        // A name that isn't ASCII may be listed in another normalization than it was opened in.
        let decomposed = prefix.span.bytes.isASCII ? nil : Array(UnicodeForms.decomposed(String(decoding: prefix, as: UTF8.self)).utf8)
        var names: [[UInt8]] = []
        try? FileIO.forEachEntry(of: Array(siblings.directory.utf8)) { entry in
            let name = [UInt8](copying: entry)
            let isMatch = if let decomposed {
                Array(UnicodeForms.decomposed(String(decoding: name, as: UTF8.self)).utf8).starts(with: decomposed)
            } else {
                name.count > prefix.count && name.starts(with: prefix)
            }
            if isMatch { names.append(name) }
            return true
        }
        names.sort { $0.lexicographicallyPrecedes($1) }
        for other in names {
            candidate.replaceContents(with: other)
            guard candidate != siblings.openedName, siblings.exists(candidate),
                  let volume = try? VolumeSet.open(siblings.path(of: candidate), index: 0, keys: keys), isFirst(volume)
            else { continue }
            swap(&name, &candidate)
            return volume
        }
        throw .missingVolume(siblings.path(of: expected).string)
    }

    private func isFirst(_ volume: OpenedVolume) -> Bool {
        let main = volume.headers.main
        return main.isVolume && main.volumeNumber == 0 && main.isSolid == opened.headers.main.isSolid
            && (volume.headers.headerEncryption == nil) == (opened.headers.headerEncryption == nil)
    }

    /// Volume `number` after `previous` (the volume found last): its new-numbering name if that's the set's, else its
    /// old-numbering one.
    mutating func next(after previous: OpenedVolume, first: OpenedVolume, number: Int) throws(RarError) -> OpenedVolume {
        var refused: (path: String, error: RarError)?
        for attempt in 0..<2 {
            guard setNext(isNew: attempt == 0) else { continue }
            do throws(RarError) {
                // The volume the archive was opened with is mapped once.
                guard let volume = try candidate == siblings.openedName ? opened : open(index: number) else { continue }
                try VolumeSet.check(volume, number: number, after: previous, first: first)
                swap(&name, &candidate)
                return volume
            } catch {
                if refused == nil { refused = (siblings.path(of: candidate).string, error) }
            }
        }
        if let refused {
            switch refused.error {
            case .disk, .truncated: throw refused.error
            default: throw .wrongVolume(refused.path)
            }
        }
        if !setNext(isNew: true) { _ = setNext(isNew: false) }
        throw .missingVolume(siblings.path(of: candidate).string)
    }

    /// Makes ``candidate`` the name after ``name`` in new or old numbering: `false` if it has none in new numbering.
    private mutating func setNext(isNew: Bool) -> Bool {
        candidate.replaceContents(with: name)
        if isNew { return !VolumeNames.isOldNumbered(name) && VolumeNames.makeNextNew(&candidate) }
        VolumeNames.makeNextOld(&candidate)
        return true
    }
}

private extension [UInt8] {
    /// Copies `other` over the array, in the memory it has when it fits.
    mutating func replaceContents(with other: [UInt8]) {
        removeAll(keepingCapacity: true)
        append(contentsOf: other)
    }
}

/// The set's other volumes, opened ahead of the search and all at once: opening one walks its headers, a page
/// fault each on a cold file (6,715 in sg2's 7 volumes: 0.48 s cold, 0.023 s warm), and a volume's walk doesn't
/// depend on another's. The search (``VolumeSearch``) still decides every volume as before; it takes one from here
/// only where its name and number are the ones opened, and the rest are dropped (unmapped) with this.
///
/// The names follow from the opened volume's alone, as the search tries them: the first (if the opened one isn't), then
/// each next, the new-numbering name if it exists, else the old one; up to the first missing, in batches (4, doubling up to
/// a core's worth), and no batch after one whose volume fails, has another number, or ends the set. (Unbounded, 33
/// non-member names after sg2 doubled its open, and on volumes `MappedFile` copies, each was copied.)
struct ParsedAhead {
    /// A volume opened (or how opening it failed), as number `index`.
    private struct Entry {
        let path: FilePath
        let index: Int
        var result: Result<OpenedVolume, RarError>?
    }

    /// In the order of their numbers, which leave out at most the opened volume's.
    private var entries: [Entry]

    var count: Int { entries.count }

    init(from opened: OpenedVolume, keys: HeaderKeys?, siblings: inout VolumeSiblings) {
        entries = Self.entries(from: opened, keys: keys, siblings: &siblings)
    }

    private static func entries(from opened: OpenedVolume, keys: HeaderKeys?, siblings: inout VolumeSiblings) -> [Entry] {
        guard var names = AheadNames(from: opened, siblings: &siblings) else { return [] }
        // Batches of 4, doubling up to a core's worth, up to the first volume that ends the set, fails, or isn't the
        // number it would be (past it the search opens nothing ahead): names that exist but aren't the set's cost one
        // batch at most, no larger than the set before it.
        let cores = max(SystemResources.current.cores, 4)
        var width = 4
        // One array for the paths, their results, and what's kept.
        var found: [Entry] = []
        found.reserveCapacity(12)
        while true {
            let start = found.count
            while found.count - start < width, let (path, index) = names.next(&siblings) {
                found.append(Entry(path: path, index: index))
            }
            let count = found.count - start
            // One volume gains nothing from another thread.
            guard count > 0 else { return found }
            guard count > 1 || start > 0 else { return [] }
            let batch = Mutex(found)
            found = []
            DispatchQueue.concurrentPerform(iterations: count) { item in
                let (path, index) = batch.withLock { ($0[start + item].path, $0[start + item].index) }
                let result = Result { () throws(RarError) in try VolumeSet.open(path, index: index, keys: keys) }
                batch.withLock { $0[start + item].result = result }
            }
            found = batch.withLock { found in
                let opened = found
                found = []
                return opened
            }
            for at in start..<found.count {
                guard case let .success(volume)? = found[at].result,
                      !volume.headers.main.volumeNumberStated || volume.headers.main.volumeNumber == found[at].index,
                      VolumeSet.continues(volume)
                else {
                    found.removeSubrange((at + 1)...)
                    return found
                }
            }
            width = min(width * 2, cores)
        }
    }

    /// The volume named `name` opened as number `index` (or how opening it failed), once; `nil` if it wasn't.
    mutating func take(_ name: [UInt8], index: Int) throws(RarError) -> OpenedVolume? {
        guard let base = entries.first?.index else { return nil }
        // Its place, or one before it past the opened volume, which isn't here.
        for skipped in 0...1 {
            let at = index - base - skipped
            guard entries.indices.contains(at), entries[at].index == index else { continue }
            // Every entry is in the opened volume's directory: the names tell them apart.
            guard let result = entries[at].result, entries[at].path.isNamed(name) else { return nil }
            entries[at].result = nil
            return try result.get()
        }
        return nil
    }
}

private extension FilePath {
    /// Whether the path's last component is `name`, byte for byte.
    func isNamed(_ name: [UInt8]) -> Bool {
        // Unsafe: the path's C string. Safe: it lives for the call; read up to its NUL.
        unsafe withPlatformString { string in
            let bytes = unsafe UnsafeRawBufferPointer(start: string, count: strlen(string))
            return unsafe bytes.count >= name.count && bytes.suffix(name.count).elementsEqual(name)
                && (bytes.count == name.count || bytes[bytes.count - name.count - 1] == UInt8(ascii: "/"))
        }
    }
}

/// The names ``ParsedAhead`` opens, one at a time: `VolumeSearch.first()`'s candidates, then `next(after:…)`'s, the opened
/// volume skipped (it's open already) or ending them if it ends the set.
private struct AheadNames {
    private let opened: OpenedVolume
    private var name: [UInt8]
    private var candidate: [UInt8]
    private var index: Int
    /// Whether ``name`` is the first volume's, not given yet.
    private var givesFirst = false

    /// `nil` when no first volume but the opened one is found under its first names (no `part1`, or a `.exe` first): the
    /// search finds what it finds without this.
    init?(from opened: OpenedVolume, siblings: inout VolumeSiblings) {
        self.opened = opened
        name = siblings.openedName
        name.reserveCapacity(name.count + 8)
        candidate = []
        candidate.reserveCapacity(name.count + 8)
        index = opened.headers.main.volumeNumber
        guard index != 0 else { return }
        index = 0
        givesFirst = true
        let isNew = !VolumeNames.isOldNumbered(name)
        // A set numbered from 0: its `000`, when there is one; else the first in new numbering, else in old.
        for attempt in 0..<3 {
            candidate.replaceContents(with: name)
            switch attempt {
            case 0: guard isNew, VolumeNames.makeZeroNew(&candidate) else { continue }
            case 1: guard isNew, VolumeNames.makeFirstNew(&candidate) else { continue }
            default: VolumeNames.makeFirstOld(&candidate)
            }
            guard siblings.exists(candidate) else { continue }
            guard candidate != siblings.openedName else { return nil }
            swap(&name, &candidate)
            return
        }
        return nil
    }

    mutating func next(_ siblings: inout VolumeSiblings) -> (path: FilePath, index: Int)? {
        if givesFirst {
            givesFirst = false
            return (siblings.path(of: name), 0)
        }
        while index + 1 < VolumeSet.maximumVolumes {
            // The new-numbering name if it exists, else the old one if it does (the opened volume does).
            candidate.replaceContents(with: name)
            if VolumeNames.isOldNumbered(name) || !VolumeNames.makeNextNew(&candidate) || !(candidate == siblings.openedName || siblings.exists(candidate)) {
                candidate.replaceContents(with: name)
                VolumeNames.makeNextOld(&candidate)
                guard candidate == siblings.openedName || siblings.exists(candidate) else { return nil }
            }
            swap(&name, &candidate)
            index += 1
            guard name == siblings.openedName else { return (siblings.path(of: name), index) }
            guard VolumeSet.continues(opened) else { return nil }
        }
        return nil
    }
}
