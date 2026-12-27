public import Disk
import Dispatch
import NativeRar
import NativeZip
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The set of volumes a file is one of, by its name: RAR's (`NAME.partN.rar`; `NAME.rar`, `NAME.r00` … `NAME.z99`), ZIP's
/// (`NAME.z01`, …, `NAME.zip`), or numbered parts of any file (`NAME.EXT.001`, …). Any volume stands for its set, which is
/// opened and expanded once.
public struct ArchiveVolumeSet: Hashable, Sendable {
    /// Equal for every volume of one set, and no other file's: whatever its number's width, and its name's case where the
    /// folder's volume folds case.
    public let key: String
    /// The set's name, which its folder gets when it's expanded.
    public let name: String

    /// The set of the file at `path`; `nil` when its name isn't a volume's. (A `.zip`'s isn't: ``isSame(_:_:)`` finds its
    /// `.z01`.)
    ///
    /// By the name, but for two that could be either: `NAME.z01` is ZIP's unless `NAME.rar` is there and `NAME.zip` isn't,
    /// or `NAME.zip` is a whole archive, and a later numbered part that's a whole archive itself, beside another, is no
    /// set's.
    package init?(of path: FilePath) {
        guard let fileName = path.lastComponent?.string else { return nil }
        let folder = path.removingLastComponent()
        if let candidates = ZipArchive.lastVolumeNames(ofFileNamed: fileName) {
            let last = candidates.first { Self.exists(folder.appending($0)) }
            let stem = FilePath(candidates[0]).stem ?? candidates[0], hasRar = Self.exists(folder.appending(stem + ".rar"))
            if let last, !ZipArchive.isLastVolume(at: folder.appending(last), ofFileNamed: fileName) {
                if !hasRar { return nil }
            } else if last != nil || !hasRar {
                key = Self.identity(folder.appending(last ?? candidates[0]))
                name = stem
                return
            }
        }
        if let set = RarArchive.volumeSet(ofFileNamed: fileName) {
            key = Self.identity(folder.appending(set.name + (set.isNewNumbering ? ".part#.rar" : ".rar")))
            name = set.name
            return
        }
        guard let part = NumberedParts(fileName: fileName) else { return nil }
        if part.number > 1, let source = try? ArchiveSource(path), source.parts == nil { return nil }
        // Not a name a file can have: `NAME.7z` beside its parts is another file.
        key = Self.identity(folder.appending(part.wholeName + ".#"))
        name = part.wholeName
    }

    /// Whether the file at `path` is one of a set's. `NAME.rar` and `NAME.zip`, which are whole archives' names too, are when
    /// the set's next file is beside them: `NAME.r00`, `NAME.z01`.
    static func isVolume(_ path: FilePath) -> Bool {
        if let stem = path.stem, let fileExtension = path.extension {
            // The extension's first letter as it's written, as RAR names the next volume.
            let next: String? = switch fileExtension.lowercased() {
            case "rar" where RarArchive.volumeSet(ofFileNamed: stem + "." + fileExtension)?.isNewNumbering != true: "\(fileExtension.prefix(1))00"
            case "zip": "\(fileExtension.prefix(1))01"
            default: nil
            }
            if let next { return exists(path.removingLastComponent().appending(stem + "." + next)) }
        }
        return ArchiveVolumeSet(of: path) != nil
    }

    /// Whether the files at `first` and `second` are one archive: the same file, or volumes of one set.
    package static func isSame(_ first: FilePath, _ second: FilePath) -> Bool {
        first == second || archiveIdentity(first) == archiveIdentity(second)
    }

    /// What tells each of `paths`' archives from the others: equal for the same file, however its folder is written, and for
    /// volumes of one set. In `paths`' order.
    ///
    /// It looks at the files' folders, and for some names at the files, on a thread that's neither the caller's nor one of
    /// Swift concurrency's: a server that doesn't answer holds it for as long as it likes.
    public static func identities(of paths: [FilePath]) async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: paths.map(archiveIdentity)) }
        }
    }

    private static func archiveIdentity(_ path: FilePath) -> String {
        // A `.zip` beside a `.z01`: the set's key is the `.zip`'s own.
        ArchiveVolumeSet(of: path)?.key ?? identity(path)
    }

    /// `paths` with only the first of each archive's files, in order.
    package static func unique(_ paths: [FilePath]) -> [FilePath] {
        guard paths.count > 1 else { return paths }
        var seen: Set<String> = []
        // A set's key, or a file's own path: a `.zip`'s is its set's key. A file given twice is the caller's choice.
        let keys = paths.map { (path: $0, set: ArchiveVolumeSet(of: $0)?.key, own: identity($0)) }
        let sets = Set(keys.compactMap(\.set))
        return keys.filter { item in
            guard let key = item.set ?? (sets.contains(item.own) ? item.own : nil) else { return true }
            return seen.insert(key).inserted
        }.map(\.path)
    }

    private static func exists(_ path: FilePath) -> Bool {
        MainThreadCalls.note("access")
        // Unsafe: the path's C string, to `access`. Safe: valid for the call.
        return unsafe path.withPlatformString { unsafe access($0, F_OK) } == 0
    }

    /// The file `path` names, whatever way its folder is written: the folder's device and inode, and the name, lowercased
    /// unless the folder is on a volume that tells case apart. The path itself, normalized, when there's no folder to ask.
    private static func identity(_ path: FilePath) -> String {
        guard let name = path.lastComponent?.string else { return path.string }
        let folder = path.removingLastComponent()
        MainThreadCalls.note("stat")
        var info = stat()
        // Unsafe: the folder's C string, to `pathconf` or `access`, and to `stat` with the local it fills. Safe: valid for
        // the calls.
        let (isFound, keepsCase) = unsafe (folder.isEmpty ? FilePath(".") : folder).withPlatformString { folder in
            #if canImport(Darwin)
            let keepsCase = unsafe pathconf(folder, _PC_CASE_SENSITIVE) == 1
            #else
            let keepsCase = true
            #endif
            return unsafe (stat(folder, &info) == 0, keepsCase)
        }
        guard isFound else { return path.lexicallyNormalized().string.lowercased() }
        return "\(info.st_dev):\(info.st_ino)/" + (keepsCase ? name : name.lowercased())
    }
}
