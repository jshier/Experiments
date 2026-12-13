internal import Bytes
internal import Disk
internal import Dispatch
internal import Foundation
internal import Synchronization
internal import System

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
    static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

    /// unrar's `GetVolNumPos`: the last digit of the volume number in a file name (0 if there's none).
    static func numberPosition(_ name: [UInt8]) -> Int {
        guard !name.isEmpty else { return 0 }
        var position = name.count - 1
        while !isDigit(name[position]), position > 0 {
            position -= 1
        }
        var number = position
        while isDigit(name[number]), number > 0 {
            number -= 1
        }
        while number > 0, name[number] != UInt8(ascii: ".") {
            if isDigit(name[number]) {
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
        return letter >= UInt8(ascii: "a") && letter <= UInt8(ascii: "z") && isDigit(name[dot + 2]) && isDigit(name[dot + 3])
    }

    /// The first volume's name in new numbering (unrar's `VolNameToFirstName`): the number's rightmost digit 1, the
    /// others 0. `nil` when the name has no number.
    static func firstNew(_ name: [UInt8]) -> [UInt8]? {
        var result = name
        let end = numberPosition(name)
        guard end > 0, isDigit(name[end]) else { return nil }
        var digit = UInt8(ascii: "1")
        var position = end
        while position > 0, isDigit(result[position]) {
            result[position] = digit
            digit = UInt8(ascii: "0")
            position -= 1
        }
        return result
    }

    /// The volume number's digits all 0 (`name.000.rar`), as some tools number sets from 0; `nil` when the name has no
    /// number.
    static func zeroNew(_ name: [UInt8]) -> [UInt8]? {
        var result = name
        var position = numberPosition(name)
        guard position > 0, isDigit(name[position]) else { return nil }
        while position > 0, isDigit(result[position]) {
            result[position] = UInt8(ascii: "0")
            position -= 1
        }
        return result
    }

    /// The first volume's name in old numbering: the extension `rar`.
    static func firstOld(_ name: [UInt8]) -> [UInt8] {
        let base = extensionDot(name).map { Array(name[..<$0]) } ?? name
        return base + Array(".rar".utf8)
    }

    /// A name as unrar's `NextVolumeName` starts from: `.rar` added when there's no extension, and a self-extractor's
    /// `.exe` or `.sfx` (or an empty extension) made `.rar`.
    static func withVolumeExtension(_ name: [UInt8]) -> [UInt8] {
        guard let dot = extensionDot(name) else { return name + Array(".rar".utf8) }
        let ext = String(decoding: name[(dot + 1)...], as: UTF8.self).lowercased()
        guard ext.isEmpty || ext == "exe" || ext == "sfx" else { return name }
        return Array(name[...dot]) + Array("rar".utf8)
    }

    /// The next volume's name in new numbering (unrar's `NextVolumeName`): the number incremented, a digit inserted on
    /// a carry past its first. `nil` when the name has no number.
    static func nextNew(_ name: [UInt8]) -> [UInt8]? {
        let name = withVolumeExtension(name)
        var result = name
        var position = numberPosition(name)
        guard position > 0, isDigit(name[position]) else { return nil }
        while true {
            result[position] += 1
            guard result[position] == UInt8(ascii: "9") + 1 else { break }
            result[position] = UInt8(ascii: "0")
            if position == 0 { break }
            position -= 1
            if !isDigit(result[position]) {
                result.insert(UInt8(ascii: "1"), at: position + 1)
                break
            }
        }
        return result
    }

    /// The set a name shows it belongs to, from the name alone (no headers): new numbering's `name.partN.rar` (`part`
    /// and the `.rar` in any case), or old numbering's `name.rar` and `name.r00` … `name.z99`. The first volume's name,
    /// the set's name (`name`), and whether it's new numbering, or `nil`. The headers say which numbering a set uses: a name ending `.partN.rar`
    /// is taken as new, as RAR 3 and later write them.
    static func set(of name: [UInt8]) -> (first: [UInt8], name: [UInt8], isNew: Bool)? {
        guard let dot = extensionDot(name), dot > 0 else { return nil }
        let ext = name[(dot + 1)...].map { $0 | 0x20 }
        if ext.elementsEqual("rar".utf8) {
            // `name.partN.rar`: digits, then `part`, then a dot.
            var position = dot
            while position > 0, isDigit(name[position - 1]) {
                position -= 1
            }
            let part = Array(".part".utf8)
            if position < dot, position >= part.count,
               name[(position - part.count)..<position].map({ $0 | 0x20 }).elementsEqual(part),
               let first = firstNew(name) {
                return (first, Array(name[..<(position - part.count)]), true)
            }
            return (name, Array(name[..<dot]), false)
        }
        // Old numbering: a letter from `r` to `z` and two digits.
        guard ext.count == 3, ext[0] >= UInt8(ascii: "r"), ext[0] <= UInt8(ascii: "z"), isDigit(ext[1]), isDigit(ext[2]) else { return nil }
        return (firstOld(name), Array(name[..<dot]), false)
    }

    /// The next volume's name in old numbering: `rar` → `r00`, `r99` → `s00`, ….
    static func nextOld(_ name: [UInt8]) -> [UInt8] {
        let name = withVolumeExtension(name)
        guard let dot = extensionDot(name), name.count - dot >= 4, isDigit(name[dot + 2]), isDigit(name[dot + 3]) else {
            // The extension's first letter kept, its digits 00 (`.rar` → `.r00`).
            guard let dot = extensionDot(name), dot + 1 < name.count else { return name + Array("00".utf8) }
            return Array(name[...(dot + 1)]) + Array("00".utf8)
        }
        var result = name
        var position = result.count - 1
        while true {
            result[position] += 1
            guard result[position] == UInt8(ascii: "9") + 1 else { break }
            if position == 0 || result[position - 1] == UInt8(ascii: ".") {
                result[position] = UInt8(ascii: "a")
                break
            }
            result[position] = UInt8(ascii: "0")
            position -= 1
        }
        return result
    }
}

/// Finds and opens every volume of a set.
enum VolumeSet {
    /// The most volumes a set may have: names run out long before (old numbering's last is `z99`).
    static let maximumVolumes = 100_000

    /// Maps and parses the volume at `path`.
    static func open(_ path: FilePath, index: Int, keys: HeaderKeys? = nil) throws(RarError) -> OpenedVolume {
        let file: MappedFile
        do throws(DiskError) {
            file = try MappedFile(path: path)
        } catch {
            throw RarError(error)
        }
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
        var ahead = ParsedAhead(from: opened, keys: keys)
        var first = opened
        if main.volumeNumber != 0 { first = try firstVolume(of: opened, ahead: &ahead) }
        var volumes = [first]
        while continues(volumes[volumes.count - 1]) {
            guard volumes.count < maximumVolumes else { throw .invalidHeader("archive (too many volumes)") }
            let previous = volumes[volumes.count - 1]
            let next = try nextVolume(after: previous, first: first, number: volumes.count, reusing: opened, ahead: &ahead)
            volumes.append(next)
        }
        return volumes
    }

    /// Whether another volume follows `volume`: its end header says so, or its last file continues.
    static func continues(_ volume: OpenedVolume) -> Bool {
        if volume.headers.nextVolume { return true }
        return volume.headers.continuing != nil
    }

    private static func directoryAndName(_ path: FilePath) -> (FilePath, [UInt8]) {
        var directory = path
        let name = directory.lastComponent.map { Array($0.string.utf8) } ?? []
        directory.removeLastComponent()
        return (directory, name)
    }

    private static func sibling(_ directory: FilePath, _ name: [UInt8]) -> FilePath {
        directory.appending(String(decoding: name, as: UTF8.self))
    }

    private static func exists(_ path: FilePath) -> Bool {
        var info = stat()
        // Unsafe: `stat` reads a C string and writes `info`. Safe: the platform string lives for the call; `info` is a
        // local `stat` the call fills.
        return unsafe path.withPlatformString { unsafe stat($0, &info) } == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// The set's first volume, from a later one.
    private static func firstVolume(of opened: OpenedVolume, ahead: inout ParsedAhead) throws(RarError) -> OpenedVolume {
        let (directory, name) = directoryAndName(opened.path)
        var candidates: [[UInt8]] = []
        if !VolumeNames.isOldNumbered(name), let new = VolumeNames.firstNew(name) {
            candidates.append(new)
            // A set numbered from 0 (`name.000.rar`): its `001` is the second volume (unrar's `VolNameToFirstName` stops at
            // `001`; unrar then reads from the volume it was given rather than the set's first).
            if let zero = VolumeNames.zeroNew(name), zero != new { candidates.append(zero) }
        }
        candidates.append(VolumeNames.firstOld(name))
        for candidate in candidates {
            let path = sibling(directory, candidate)
            guard exists(path), let volume = try? open(path, index: 0, ahead: &ahead), isFirst(volume, of: opened) else { continue }
            return volume
        }
        // A first volume with another extension (a self-extractor's `.exe`): any `base.*` that says it's first.
        let base = VolumeNames.extensionDot(candidates[0]).map { Array(candidates[0][..<$0]) } ?? candidates[0]
        let prefix = String(decoding: base + [UInt8(ascii: ".")], as: UTF8.self)
        if let names = try? FileManager.default.contentsOfDirectory(atPath: directory.string) {
            for other in names.sorted() where other.hasPrefix(prefix) && other.utf8.count > prefix.utf8.count {
                let path = directory.appending(other)
                guard path != opened.path, exists(path), let volume = try? open(path, index: 0, keys: ahead.keys), isFirst(volume, of: opened) else { continue }
                return volume
            }
        }
        throw .missingVolume(sibling(directory, candidates[0]).string)
    }

    private static func isFirst(_ volume: OpenedVolume, of later: OpenedVolume) -> Bool {
        let main = volume.headers.main
        return main.isVolume && main.volumeNumber == 0 && main.isSolid == later.headers.main.isSolid && (volume.headers.headerEncryption == nil) == (later.headers.headerEncryption == nil)
    }

    /// Volume `number` after `previous`: its new-numbering name if that's the set's, else its old-numbering one.
    private static func nextVolume(after previous: OpenedVolume, first: OpenedVolume, number: Int, reusing opened: OpenedVolume, ahead: inout ParsedAhead) throws(RarError) -> OpenedVolume {
        let (directory, name) = directoryAndName(previous.path)
        // The new-numbering name first, then the old one (no array of candidates: two names, tried in turn).
        let new = VolumeNames.isOldNumbered(name) ? nil : VolumeNames.nextNew(name)
        let old = VolumeNames.nextOld(name)
        var refused: (path: FilePath, error: RarError)?
        for candidate in 0..<2 {
            guard let candidateName = candidate == 0 ? new : old else { continue }
            let path = sibling(directory, candidateName)
            guard exists(path) else { continue }
            do throws(RarError) {
                // The volume the archive was opened with is mapped once.
                let volume = try path == opened.path ? opened : open(path, index: number, ahead: &ahead)
                try check(volume, number: number, after: previous, first: first)
                return volume
            } catch {
                if refused == nil { refused = (path, error) }
            }
        }
        if let refused {
            switch refused.error {
            case .disk, .truncated: throw refused.error
            default: throw .wrongVolume(refused.path.string)
            }
        }
        throw .missingVolume(sibling(directory, new ?? old).string)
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

extension VolumeSet {
    /// Opens `path` as volume `index`: from `ahead` if it was opened there.
    private static func open(_ path: FilePath, index: Int, ahead: inout ParsedAhead) throws(RarError) -> OpenedVolume {
        if let volume = try ahead.take(path, index: index) { return volume }
        return try open(path, index: index, keys: ahead.keys)
    }

    /// The set's other volumes, opened ahead of the search and all at once: opening one walks its headers, a page
    /// fault each on a cold file (6,715 in sg2's 7 volumes: 0.48 s cold, 0.023 s warm), and a volume's walk doesn't
    /// depend on another's. The search (`volumes(from:)`) still decides every volume as before; it takes one from here
    /// only where its path and number are the ones opened, and the rest are dropped (unmapped) with this.
    ///
    /// The names follow from the opened volume's alone, as the search tries them: the first (if the opened one isn't), then
    /// each next, the new-numbering name if it exists, else the old one; up to the first missing, in batches (4, doubling up to
    /// a core's worth), and no batch after one whose volume fails, has another number, or ends the set. (Unbounded, 33
    /// non-member names after sg2 doubled its open, and on volumes `MappedFile` copies, each was copied.)
    struct ParsedAhead {
        private var volumes: [FilePath: (index: Int, result: Result<OpenedVolume, RarError>)] = [:]
        /// How encrypted headers are read (the volumes opened here and by the search).
        private(set) var keys: HeaderKeys?

        init() {}

        init(from opened: OpenedVolume, keys: HeaderKeys? = nil) {
            self.keys = keys
            let (directory, openedName) = VolumeSet.directoryAndName(opened.path)
            /// The new-numbering name if it exists, else the old one if it does.
            func existing(_ new: [UInt8]?, _ old: [UInt8]) -> (name: [UInt8], path: FilePath)? {
                if let new {
                    let path = VolumeSet.sibling(directory, new)
                    if VolumeSet.exists(path) { return (new, path) }
                }
                let path = VolumeSet.sibling(directory, old)
                return VolumeSet.exists(path) ? (old, path) : nil
            }
            // The names, one at a time (`next()`): `firstVolume`'s candidates, then `nextVolume`'s, the opened volume
            // skipped (it's open already) or ending them if it ends the set.
            var name = openedName
            var index = opened.headers.main.volumeNumber
            var first: (path: FilePath, index: Int)?
            if index != 0 {
                let new = VolumeNames.isOldNumbered(openedName) ? nil : VolumeNames.firstNew(openedName)
                // A set numbered from 0: its `000`, when there is one.
                let zero = VolumeNames.isOldNumbered(openedName) ? nil : VolumeNames.zeroNew(openedName)
                var zeroFound: (name: [UInt8], path: FilePath)?
                if let zero, zero != new, VolumeSet.exists(VolumeSet.sibling(directory, zero)) {
                    zeroFound = (zero, VolumeSet.sibling(directory, zero))
                }
                // No first, or only the opened volume under its first name (no `part1`, or a `.exe` first): the search
                // finds what it finds without this.
                guard let found = zeroFound ?? existing(new, VolumeNames.firstOld(openedName)), found.path != opened.path else { return }
                first = (found.path, 0)
                name = found.name
                index = 0
            }
            func next() -> (path: FilePath, index: Int)? {
                if let pending = first {
                    first = nil
                    return pending
                }
                while index + 1 < VolumeSet.maximumVolumes {
                    let new = VolumeNames.isOldNumbered(name) ? nil : VolumeNames.nextNew(name)
                    guard let (following, path) = existing(new, VolumeNames.nextOld(name)) else { return nil }
                    name = following
                    index += 1
                    guard path == opened.path else { return (path, index) }
                    guard VolumeSet.continues(opened) else { return nil }
                }
                return nil
            }
            // Batches of 4, doubling up to a core's worth, up to the first volume that ends the set, fails, or isn't the
            // number it would be (past it the search opens nothing ahead): names that exist but aren't the set's cost one
            // batch at most, no larger than the set before it.
            let cores = max(ProcessInfo.processInfo.activeProcessorCount, 4)
            var width = 4
            while true {
                var batch: [(path: FilePath, index: Int)] = []
                while batch.count < width, let item = next() {
                    batch.append(item)
                }
                // One volume gains nothing from another thread.
                guard batch.count > 1 || !volumes.isEmpty, !batch.isEmpty else { return }
                let candidates = batch, keys = keys
                let results = Mutex([Result<OpenedVolume, RarError>?](repeating: nil, count: candidates.count))
                DispatchQueue.concurrentPerform(iterations: candidates.count) { item in
                    let result = Result { () throws(RarError) in try VolumeSet.open(candidates[item].path, index: candidates[item].index, keys: keys) }
                    results.withLock { $0[item] = result }
                }
                let parsed = results.withLock { $0 }
                for (item, result) in parsed.enumerated() {
                    guard let result else { return }
                    volumes[candidates[item].path] = (candidates[item].index, result)
                    guard case let .success(volume) = result, !volume.headers.main.volumeNumberStated || volume.headers.main.volumeNumber == candidates[item].index,
                          VolumeSet.continues(volume)
                    else { return }
                }
                width = min(width * 2, cores)
            }
        }

        /// The volume at `path` opened as number `index` (or how opening it failed), once; `nil` if it wasn't.
        mutating func take(_ path: FilePath, index: Int) throws(RarError) -> OpenedVolume? {
            guard let entry = volumes[path], entry.index == index else { return nil }
            volumes[path] = nil
            return try entry.result.get()
        }
    }
}
