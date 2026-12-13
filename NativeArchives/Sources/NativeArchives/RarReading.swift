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

    /// Opens the set of the volume at `path` (every volume found and read), with the password if there's one, as
    /// ``SevenZipReading`` opens 7z: encrypted headers need it to open (a wrong one fails their check); encrypted data
    /// alone opens without one, and is asked for before anything is extracted, checked by `checkPassword()` (RAR5's
    /// check value, or the smallest encrypted file decoded). What this reader can't read is
    /// ``ArchiveError/unsupported(_:)``: formats newer than RAR5.
    static func open(_ path: FilePath, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive.Reader {
        let name = path.lastComponent?.string ?? path.string
        let password = credentials[.password]
        let archive: RarArchive
        do throws(RarError) {
            archive = try RarArchive(path: path, password: password)
        } catch {
            switch error {
            case .passwordRequired: throw .credential(CredentialRequest(kind: .password))
            case .passwordIncorrect: throw .credential(CredentialRequest(kind: .password, isRetry: true))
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
        if archive.hasEncryptedData {
            guard password != nil else { throw .credential(CredentialRequest(kind: .password)) }
            if archive.checkPassword() == false { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
        }
        return .rar(archive)
    }

    /// Disk's report as the summary: Unix modes applied as unrar applies them (less the umask, special bits as asked),
    /// owners as asked, older versions of files and links leaving the destination skipped. A password failure mid-way
    /// (RAR 1.5–4.x can't tell a wrong password from damage before decoding) asks for the password again.
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        let rarOptions = options.rarOptions
        let result: RarSummary
        do throws(RarError) {
            result = try await archive.extract(into: destination, options: rarOptions)
        } catch {
            if error.isPasswordFailure, archive.hasEncryptedData, !archive.needsPassword {
                throw .credential(CredentialRequest(kind: .password, isRetry: true))
            }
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
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(RarError) {
            return try await archive.verify(options: options.rarOptions).map { ArchiveFailure(path: $0.path.string, error: .rar($0.error)) }
        } catch {
            throw .rar(error)
        }
    }
}

package extension ArchiveOptions {
    /// NativeRar's options from these: Disk's settings, the policies, and the decoders only when ``decoders`` says
    /// (else RAR's own default). The password is the archive's.
    var rarOptions: RarExtractionOptions {
        var rarOptions = RarExtractionOptions()
        rarOptions.disk = disk
        rarOptions.existingItems = existingItems
        rarOptions.keepsSpecialBits = keepsSpecialBits
        rarOptions.restoresOwnership = restoresOwnership
        if let decoders { rarOptions.maxDecoders = decoders }
        return rarOptions
    }
}
