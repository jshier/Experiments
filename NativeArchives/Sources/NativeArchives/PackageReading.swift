import Bytes
import Disk
import NativeAEA
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension ArchiveFormat {
    /// Whether `path` is a folder (an old package, written before packages were files).
    static func isFolder(_ path: FilePath) -> Bool {
        // `lstat`, not Foundation's `URL.resourceValues`: the first of those in a process starts CoreServices and CarbonCore (every volume
        // listed), 3 M instructions of each launch that opens a `.pkg`. The same answer: a symbolic link to a folder isn't one.
        var info = stat()
        // Unsafe: the path as a C string, valid for the call; `info` is a local.
        return unsafe path.withPlatformString { unsafe lstat($0, &info) } == 0 && info.st_mode & S_IFMT == S_IFDIR
    }
}

package extension Archive {
    /// What `test` can't check of a XAR archive or a package, though nothing says it's damaged: checksums in styles this doesn't compute.
    var uncheckedMembers: String? {
        switch reader {
        case let .xar(archive): XARReading.uncheckedMembers(of: archive)
        case let .package(package, _): XARReading.uncheckedMembers(package.uncheckedMembers)
        default: nil
        }
    }
}

extension Archive {
    /// Opens an installer package: its members, then its payloads and scripts, each in the folder `pkgutil --expand-full` gives it.
    static func openPackage(_ source: ArchiveSource) throws(ArchiveError) -> Reader {
        let file = try source.openFile()
        let mapping: MappedFile
        do throws(ArchiveError) {
            mapping = if let parts = source.parts {
                try source.joined(parts)
            } else {
                try rethrowing(as: { ArchiveError(opening: source.path, $0) }) { () throws(DiskError) in try MappedFile(path: source.path) }
            }
        } catch {
            file.close()
            throw error
        }
        let name = source.path.lastComponent?.string ?? source.path.string
        return try rethrowing(as: { ArchiveError(opening: $0, named: name) }) { () throws(XARError) in
            try Reader.package(InstallerPackage(file: file, mapping: mapping, path: source.wholePath), PartFailures())
        }
    }

    /// `package` as the archives it's made of.
    static func reading(_ package: InstallerPackage, _ failures: PartFailures) -> CompositeReading {
        var parts = [CompositeReading.Part(folder: [], reading: XARReading(archive: package.members))]
        var problems: [ArchiveFailure] = []
        for payload in package.payloads {
            switch payload.archive {
            case let .success(archive):
                parts.append(CompositeReading.Part(
                    folder: payload.folder, reading: AppleReading(archive: archive, format: .cpio), estimatedByteCount: archive.estimatedByteCount
                ))
            case let .failure(error):
                problems.append(ArchiveFailure(path: String(decoding: payload.folder, as: UTF8.self), error: ArchiveError(opening: error)))
            }
        }
        return CompositeReading(
            format: .installerPackage, parts: parts, unopened: problems, listingFailures: failures,
            forEachTopPath: { package.members.forEachPath($0) }, end: { package.close() }
        )
    }
}
