import Disk
import Native7z
import System

/// 7z behind ``ArchiveReading``: Native7z's archive, with the password it was opened with (if it's encrypted).
struct SevenZipReading: ArchiveReading {
    let archive: SevenZipArchive
    let password: String?

    var format: ArchiveFormat { .sevenZip }

    func close() {
        archive.close()
    }

    /// Opens `path`: an encrypted header needs the password to open (a wrong one fails its decoding or CRC); encrypted
    /// data alone opens without one, and is asked for before anything is extracted, checked against the first
    /// encrypted folder.
    static func open(_ path: FilePath, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive.Reader {
        let password = credentials[.password]
        let archive: SevenZipArchive
        do throws(SevenZipError) {
            archive = try SevenZipArchive(path: path, password: password)
        } catch {
            switch error {
            case .passwordRequired: throw .credential(CredentialRequest(kind: .password))
            case .incorrectPassword: throw .credential(CredentialRequest(kind: .password, isRetry: true))
            default: throw .sevenZip(error)
            }
        }
        if archive.hasEncryptedData {
            guard password != nil else { throw .credential(CredentialRequest(kind: .password)) }
            // What isn't about the password (a method this reader lacks) is said as itself, not as a wrong password.
            let matches: Bool?
            do throws(SevenZipError) {
                matches = try archive.checkPassword()
            } catch {
                throw .sevenZip(error)
            }
            if matches == false { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
        }
        return .sevenZip(archive, password: password)
    }

    /// Disk's report as the summary. A password failure mid-way (traditional 7z can't tell a wrong password from
    /// damage before decoding) asks for the password again.
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var sevenZipOptions = options.sevenZipOptions
        sevenZipOptions.password = password
        let result: SevenZipSummary
        do throws(SevenZipError) {
            result = try await archive.extract(into: destination, options: sevenZipOptions)
        } catch {
            if error.isPasswordFailure, password != nil { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
            throw .sevenZip(error)
        }
        return ArchiveSummary(report: result.report, failures: result.failures.map { ArchiveFailure(path: $0.path.string, error: .sevenZip($0.error)) })
    }

    /// Anti-items (deletions recorded by an update) aren't listed: nothing is extracted for them.
    @concurrent func list(options _: ArchiveOptions, _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError) {
        for entry in archive.entries where !entry.isAnti {
            let kind: ArchiveEntry.Kind = switch entry.kind {
            case .file: .file
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            }
            let time = entry.modificationTime.map { ArchiveEntry.date(seconds: $0.seconds, nanoseconds: $0.nanoseconds) }
            body(ArchiveEntry(path: entry.path, kind: kind, size: Int(clamping: entry.size), linkTarget: nil, modificationTime: time))
        }
    }

    /// Every entry checked, each failure reported; a cancellation before the last folder is thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        var sevenZipOptions = options.sevenZipOptions
        sevenZipOptions.password = password
        do throws(SevenZipError) {
            return try await archive.verify(options: sevenZipOptions).map { ArchiveFailure(path: $0.path.string, error: .sevenZip($0.error)) }
        } catch {
            throw .sevenZip(error)
        }
    }
}

package extension ArchiveOptions {
    /// Native7z's options from these: Disk's settings, the policies, and the decoders only when ``decoders`` says (else
    /// 7z's own default). The password is the reader's.
    var sevenZipOptions: SevenZipExtractionOptions {
        var sevenZipOptions = SevenZipExtractionOptions()
        sevenZipOptions.disk = disk
        sevenZipOptions.existingItems = existingItems
        sevenZipOptions.keepsSpecialBits = keepsSpecialBits
        if let decoders { sevenZipOptions.maxDecoders = decoders }
        return sevenZipOptions
    }
}
