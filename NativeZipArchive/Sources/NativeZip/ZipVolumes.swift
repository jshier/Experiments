internal import Bytes
import Disk

/// The files of a split archive, and where each starts.
///
/// Two kinds: a set the ZIP format itself describes (`NAME.z01`, `NAME.z02`, …, then `NAME.zip`; `zip -s`, WinZip), whose
/// records name a disk and an offset in it, and one a tool cut without looking (`NAME.zip.001`, …; `7zz -v`), whose
/// offsets are the whole's.
@usableFromInline
final class ZipVolumes: Sendable {
    /// The files, in order.
    let paths: [FilePath]
    @usableFromInline let parts: MappedParts
    /// Whether offsets count from the start of the disk they name; from the whole's start otherwise.
    let countsByDisk: Bool

    init(paths: [FilePath], parts: MappedParts, countsByDisk: Bool) {
        self.paths = paths
        self.parts = parts
        self.countsByDisk = countsByDisk
    }

    /// Where `offset` on `disk` is in the whole: `nil` past the parts, or for a disk there isn't.
    func position(disk: UInt32, offset: UInt64) -> UInt64? {
        guard countsByDisk else { return disk == 0 ? offset : nil }
        // (Its end is the next one's start: an archiver may say either.)
        guard disk < parts.partCount, offset <= UInt64(parts.part(Int(disk)).range.count) else { return nil }
        return UInt64(parts.start(ofPart: Int(disk))) + offset
    }

    /// The files with their sizes, as Disk's sets have them.
    var files: SplitParts {
        SplitParts(paths: paths, sizes: (0..<parts.partCount).map { parts.part($0).range.count }, wholePath: paths[0])
    }

    /// The first `count` files.
    func prefix(_ count: Int) -> ZipVolumes {
        ZipVolumes(paths: Array(paths[..<count]), parts: MappedParts((0..<count).map { parts.part($0) }), countsByDisk: countsByDisk)
    }

    /// The files before the first that starts at `end` or past it.
    func prefix(endingAt end: Int) -> ZipVolumes {
        var count = paths.count
        while count > 1, parts.start(ofPart: count - 1) >= end { count -= 1 }
        return count == paths.count ? self : prefix(count)
    }

    // MARK: Finding

    /// The set `path` is one of, when it isn't a whole archive itself.
    ///
    /// - Parameters:
    ///   - file: `path`'s mapping.
    ///   - lastDisk: The disk its end record says it's on, if it has one.
    /// - Returns: `nil` when neither its end record nor its name says it's part of a set.
    /// - Throws: ``ZipError/missingVolume(_:)`` naming the first that isn't there.
    static func find(_ path: FilePath, file: MappedFile, lastDisk: UInt32?) throws(ZipError) -> ZipVolumes? {
        // The last disk of a set, whatever its name.
        if let lastDisk, lastDisk > 0 { return try disks(before: path, file: file, last: lastDisk) }
        guard let name = path.lastComponent?.string else { return nil }
        if let part = NumberedParts(fileName: name) { return try numbered(part, path: path) }
        guard let last = lastName(ofDisk: name) else { return nil }
        // A set's earlier disk: the last one says how many there are.
        for candidate in last.names {
            let lastPath = path.removingLastComponent().appending(candidate)
            let lastFile: MappedFile
            do throws(DiskError) {
                lastFile = try MappedFile(path: lastPath)
            } catch {
                if error.isMissingFile { continue }
                throw ZipError(error)
            }
            // Cut short: this file's set doesn't end there. Whole, or a shorter set's: another archive.
            guard let disk = ZipArchive.lastDisk(lastFile) else { throw .shortVolume(lastPath.string) }
            guard disk >= last.number else { return nil }
            return try disks(before: lastPath, file: lastFile, last: disk)
        }
        throw .missingVolume(path.removingLastComponent().appending(last.names[0]).string)
    }

    /// A set cut without looking, from any of its parts.
    private static func numbered(_ part: NumberedParts, path: FilePath) throws(ZipError) -> ZipVolumes {
        do throws(DiskError) {
            let set = try part.parts(beside: path)
            return try ZipVolumes(paths: set.paths, parts: MappedParts(paths: set.paths), countsByDisk: false)
        } catch {
            if case let .system("open", path: first, .noSuchFileOrDirectory) = error { throw .missingVolume(first) }
            throw ZipError(error)
        }
    }

    /// The disks `NAME.z01`, … before `lastPath` (`NAME.zip`), which says it's disk `last` of them (from 0).
    ///
    /// Opened in turn, so a hostile count stops at the first that isn't there.
    private static func disks(before lastPath: FilePath, file: MappedFile, last: UInt32) throws(ZipError) -> ZipVolumes {
        let folder = lastPath.removingLastComponent()
        guard let name = lastPath.lastComponent else { throw .notAZipArchive }
        // `zip` → `z01`, `zipx` → `zx01`, in the last's own case; anything else as `zip`.
        let ext = name.extension ?? "zip"
        let isExtended = ext.lowercased() == "zipx"
        let isUppercase = ext.first == "Z"
        let letters = [isExtended ? "zx" : "z", isExtended ? "ZX" : "Z"]
        var spelling = letters[isUppercase ? 1 : 0]
        var paths: [FilePath] = [], parts: [MappedParts.Part] = []
        for number in 1...last {
            let digits = String(number)
            let suffix = digits.utf8.count < 2 ? "0" + digits : digits
            var path = folder.appending("\(name.stem).\(spelling)\(suffix)")
            do throws(DiskError) {
                let mapped: MappedFile
                do throws(DiskError) {
                    mapped = try MappedFile(path: path)
                } catch {
                    // The first decides the set's spelling: the other case, where the volume tells them apart.
                    guard number == 1, error.isMissingFile else { throw error }
                    let other = letters[isUppercase ? 0 : 1]
                    let otherPath = folder.appending("\(name.stem).\(other)\(suffix)")
                    guard let found = try? MappedFile(path: otherPath) else { throw error }
                    (mapped, path, spelling) = (found, otherPath, other)
                }
                parts.append(.init(file: mapped, range: 0..<mapped.count))
                paths.append(path)
            } catch {
                if error.isMissingFile { throw .missingVolume(path.string) }
                throw ZipError(error)
            }
        }
        parts.append(.init(file: file, range: 0..<file.count))
        paths.append(lastPath)
        return ZipVolumes(paths: paths, parts: MappedParts(parts), countsByDisk: true)
    }

    /// Whether the file at `path`, named as a set's last disk (`NAME.zip`), is beside one's first (`NAME.z01`, which starts
    /// with a split archive's marker).
    static func isLast(_ path: FilePath) -> Bool {
        guard let name = path.lastComponent, let ext = name.extension?.lowercased(), ext == "zip" || ext == "zipx" else { return false }
        let folder = path.removingLastComponent()
        return (ext == "zip" ? ["z01", "Z01"] : ["zx01", "ZX01"]).contains { first in
            guard let file = try? MappedFile(path: folder.appending("\(name.stem).\(first)")), file.count >= 4 else { return false }
            return UInt32(littleEndian: file.bytes.load(fromByteOffset: 0, as: UInt32.self)) == 0x0807_4B50
        }
    }

    /// The last disk's possible names for an earlier one's (`NAME.z03` → `NAME.zip`, in the same case first), and the
    /// disk's number. `nil` for any other name.
    static func lastName(ofDisk name: String) -> (names: [String], number: UInt32)? {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        let stem = name[..<dot], ext = name[name.index(after: dot)...]
        guard let letter = ext.first, letter == "z" || letter == "Z" else { return nil }
        var digits = ext.dropFirst()
        let isExtended = digits.first == "x" || digits.first == "X"
        if isExtended { digits = digits.dropFirst() }
        guard (2...9).contains(digits.count), digits.utf8.allSatisfy(\.isASCIIDigit), let number = UInt32(digits), number > 0 else { return nil }
        let names = isExtended ? ["zipx", "ZIPX"] : ["zip", "ZIP"]
        return ((letter == "z" ? names : names.reversed()).map { "\(stem).\($0)" }, number)
    }
}

public extension ZipArchive {
    /// The names a split archive's last file may have, for the name of an earlier one: `NAME.zip` (or `NAME.ZIP`) for
    /// `NAME.z01`, `NAME.zipx` for `NAME.zx01`. `nil` for any other name.
    ///
    /// By the name alone: old RAR volumes are named `NAME.z00` to `NAME.z99` too, after seven hundred others.
    static func lastVolumeNames(ofFileNamed name: String) -> [String]? {
        ZipVolumes.lastName(ofDisk: name)?.names
    }

    /// Whether the file at `last` ends the set a file named `name` (`NAME.z03`) is of, as its name says: its end record
    /// says it's a later disk, or it has none (it's cut short). `false` for a whole archive, or a shorter set's end, which
    /// `name` was left beside.
    static func isLastVolume(at last: FilePath, ofFileNamed name: String) -> Bool {
        guard let number = ZipVolumes.lastName(ofDisk: name)?.number, let file = try? MappedFile(path: last) else { return false }
        return lastDisk(file).map { $0 >= number } ?? true
    }

    /// Whether the file at `path` is a whole archive by itself: it ends with an end record, which doesn't say it's one of
    /// several disks. `false` when it can't be read. Nothing else is looked at.
    static func isWholeArchive(at path: FilePath) -> Bool {
        guard let file = try? MappedFile(path: path) else { return false }
        return endsWhole(file)
    }
}

extension DiskError {
    /// Whether it's a file that isn't there.
    var isMissingFile: Bool {
        if case .system(_, _, .noSuchFileOrDirectory) = self { true } else { false }
    }
}
