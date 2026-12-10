internal import Bytes
internal import Disk
internal import Foundation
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

    /// A header's name, from this volume's bytes.
    func name(of header: FileHeader) -> [UInt8] {
        [UInt8](copying: file.bytes.extracting(header.name))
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
    static func open(_ path: FilePath, index: Int) throws(RarError) -> OpenedVolume {
        let file: MappedFile
        do throws(DiskError) {
            file = try MappedFile(path: path)
        } catch {
            throw RarError(error)
        }
        let headers = try HeaderParser.volume(file.bytes, index: index)
        return OpenedVolume(path: path, file: file, headers: headers)
    }

    /// Every volume of the archive `path` is one of: just it unless it's a volume; else from the first to the last.
    static func volumes(from path: FilePath) throws(RarError) -> [OpenedVolume] {
        let opened = try open(path, index: 0)
        let main = opened.headers.main
        guard main.isVolume, opened.headers.headerEncryption == nil else { return [opened] }
        var first = opened
        if main.volumeNumber != 0 { first = try firstVolume(of: opened) }
        var volumes = [first]
        while continues(volumes[volumes.count - 1]) {
            guard volumes.count < maximumVolumes else { throw .invalidHeader("archive (too many volumes)") }
            let previous = volumes[volumes.count - 1]
            let next = try nextVolume(after: previous, first: first, number: volumes.count, reusing: opened)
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
    private static func firstVolume(of opened: OpenedVolume) throws(RarError) -> OpenedVolume {
        let (directory, name) = directoryAndName(opened.path)
        var candidates: [[UInt8]] = []
        if !VolumeNames.isOldNumbered(name), let new = VolumeNames.firstNew(name) { candidates.append(new) }
        candidates.append(VolumeNames.firstOld(name))
        for candidate in candidates {
            let path = sibling(directory, candidate)
            guard exists(path), let volume = try? open(path, index: 0), isFirst(volume, of: opened) else { continue }
            return volume
        }
        // A first volume with another extension (a self-extractor's `.exe`): any `base.*` that says it's first.
        let base = VolumeNames.extensionDot(candidates[0]).map { Array(candidates[0][..<$0]) } ?? candidates[0]
        let prefix = String(decoding: base + [UInt8(ascii: ".")], as: UTF8.self)
        if let names = try? FileManager.default.contentsOfDirectory(atPath: directory.string) {
            for other in names.sorted() where other.hasPrefix(prefix) && other.utf8.count > prefix.utf8.count {
                let path = directory.appending(other)
                guard path != opened.path, exists(path), let volume = try? open(path, index: 0), isFirst(volume, of: opened) else { continue }
                return volume
            }
        }
        throw .missingVolume(sibling(directory, candidates[0]).string)
    }

    private static func isFirst(_ volume: OpenedVolume, of later: OpenedVolume) -> Bool {
        let main = volume.headers.main
        return main.isVolume && main.volumeNumber == 0 && main.isSolid == later.headers.main.isSolid && volume.headers.headerEncryption == nil
    }

    /// Volume `number` after `previous`: its new-numbering name if that's the set's, else its old-numbering one.
    private static func nextVolume(after previous: OpenedVolume, first: OpenedVolume, number: Int, reusing opened: OpenedVolume) throws(RarError) -> OpenedVolume {
        let (directory, name) = directoryAndName(previous.path)
        var candidates: [[UInt8]] = []
        if !VolumeNames.isOldNumbered(name), let new = VolumeNames.nextNew(name) { candidates.append(new) }
        candidates.append(VolumeNames.nextOld(name))
        var refused: (path: FilePath, error: RarError)?
        for candidate in candidates {
            let path = sibling(directory, candidate)
            guard exists(path) else { continue }
            do throws(RarError) {
                // The volume the archive was opened with is mapped once.
                let volume = path == opened.path ? opened : try open(path, index: number)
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
        throw .missingVolume(sibling(directory, candidates[0]).string)
    }

    /// Whether `volume` is the set's volume `number`, following `previous`.
    static func check(_ volume: OpenedVolume, number: Int, after previous: OpenedVolume, first: OpenedVolume) throws(RarError) {
        let main = volume.headers.main
        guard main.isVolume, main.volumeNumber == number, main.isSolid == first.headers.main.isSolid else {
            throw .wrongVolume(volume.path.string)
        }
        // Header encryption can't change between volumes.
        guard volume.headers.headerEncryption == nil else { throw .wrongVolume(volume.path.string) }
        // A file split across the boundary continues, by name; nothing continues otherwise.
        let open = previous.headers.continuing
        let next = volume.headers.continuation
        if let open {
            guard let next, volume.name(of: next) == previous.name(of: open), next.isService == open.isService else {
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
