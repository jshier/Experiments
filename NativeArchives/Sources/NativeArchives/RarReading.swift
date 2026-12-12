import Disk
import NativeRar
import System

/// RAR behind ``ArchiveReading``: NativeRar's archive, any volume of a set opened as the set.
struct RarReading: ArchiveReading {
    let archive: RarArchive

    var format: ArchiveFormat { .rar }

    func close() {
        archive.close()
    }

    /// Opens the set of the volume at `path` (every volume found and read). What this reader can't read is
    /// ``ArchiveError/unsupported(_:)``, not damage and not a password to ask for: encrypted archives (headers or
    /// data), which can't be decrypted yet, and RAR 1.4, RAR 1.5–4.x, and formats newer than RAR5.
    static func open(_ path: FilePath) throws(ArchiveError) -> Archive.Reader {
        let name = path.lastComponent?.string ?? path.string
        let archive: RarArchive
        do throws(RarError) {
            archive = try RarArchive(path: path)
        } catch {
            switch error {
            case .passwordRequired: throw .unsupported("“\(name)”, an encrypted RAR archive,")
            case let .unsupportedVersion(version):
                let what = switch version {
                case .rar14, .rar15: "a \(version) archive"
                // "a RAR format newer than 5 (…)"
                case .future: version.description
                }
                throw .unsupported("“\(name)”, \(what),")
            default: throw .rar(error)
            }
        }
        if archive.hasEncryptedData { throw .unsupported("“\(name)”, an encrypted RAR archive,") }
        return .rar(archive)
    }

    /// Disk's report as the summary: Unix modes applied as unrar applies them (less the umask, special bits as asked),
    /// owners as asked, older versions of files and links leaving the destination skipped.
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var rarOptions = RarExtractionOptions()
        rarOptions.disk = options.disk
        rarOptions.existingItems = options.existingItems
        rarOptions.keepsSpecialBits = options.keepsSpecialBits
        rarOptions.restoresOwnership = options.restoresOwnership
        let result: RarSummary
        do throws(RarError) {
            result = try await archive.extract(into: destination, options: rarOptions)
        } catch {
            throw .rar(error)
        }
        return ArchiveSummary(report: result.report, failures: result.failures.map { ArchiveFailure(path: $0.path.string, error: .rar($0.error)) })
    }

    @concurrent func list(options _: ArchiveOptions, _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError) {
        for entry in archive.entries {
            let kind: ArchiveEntry.Kind = switch entry.kind {
            // A copy of an earlier file is a file of its own once extracted.
            case .file, .fileCopy: .file
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            case .hardLink: .hardLink
            }
            let time = entry.modificationTime.map { ArchiveEntry.date(seconds: $0.seconds, nanoseconds: $0.nanoseconds) }
            body(ArchiveEntry(
                path: entry.path, kind: kind, size: Int(clamping: entry.size ?? 0), linkTarget: entry.linkTarget, modificationTime: time
            ))
        }
    }

    /// Every file checked, each failure reported; a cancellation before the last is thrown.
    @concurrent func verify(options _: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(RarError) {
            return try await archive.verify().map { ArchiveFailure(path: $0.path.string, error: .rar($0.error)) }
        } catch {
            throw .rar(error)
        }
    }
}
