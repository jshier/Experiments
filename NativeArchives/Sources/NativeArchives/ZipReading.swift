import Disk
import NativeZip
import System

/// ZIP behind ``ArchiveReading``: NativeZip's archive, with the password it was opened with.
struct ZipReading: ArchiveReading {
    let zip: ZipArchive
    let password: String?

    var format: ArchiveFormat { .zip }

    /// A mapping, released with the last copy of the reader: nothing to close.
    func close() {}

    /// Opens `path`: a password is needed if any entry is encrypted, checked against the first encrypted file (its
    /// check bytes, or AES's verification value).
    static func open(_ path: FilePath, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive.Reader {
        let zip: ZipArchive
        do throws(ZipError) {
            zip = try ZipArchive(path: path)
        } catch {
            throw .zip(error)
        }
        let password = credentials[.password]
        // A file's: a directory flagged encrypted has no encryption header to check against.
        guard let encrypted = zip.entries.first(where: { $0.isEncrypted && $0.kind != .directory }) else {
            return .zip(zip, password: password)
        }
        guard let password else { throw .credential(CredentialRequest(kind: .password)) }
        // As nunzip checks before it extracts. Entries may use different passwords: one that fails later asks again
        // (`extract`).
        guard zip.passwordMatches(password, for: encrypted) else { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
        return .zip(zip, password: password)
    }

    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var zipOptions = options.zip
        zipOptions.password = password
        // The archive layer's Disk settings win over ZIP's own: its writers (NativeZip uses no more than the archive
        // has files), file system width, and `stopsOnFirstFailure` (on by default: the first failure is thrown).
        zipOptions.disk = options.disk
        zipOptions.restoresOwnership = options.restoresOwnership
        zipOptions.keepsSpecialBits = options.keepsSpecialBits
        if options.archiveUtility {
            zipOptions.restoresLinkTimestamps = true
            zipOptions.decomposesNames = true
        }
        zipOptions.overwrite = switch options.existingItems {
        case .replace: .always
        case .skip, .fail: .never
        }
        // ZIP has no failing policy: under `.fail`, a kept item is the entry's failure.
        var kept: [String] = []
        let observer = ZipExtractionObserver(onEvent: { event in
            if case let .skipped(_, path) = event { kept.append(path.string) }
        })
        let result: ZipExtractionSummary
        do throws(ZipError) {
            result = try await zip.extract(into: destination, options: zipOptions, observer: observer)
        } catch {
            if password != nil, case .incorrectPassword = error { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
            if let password, zip.mayBeWrongPassword(error, password: password) { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
            throw .zip(error)
        }
        var failures = result.failures.map { ArchiveFailure(path: $0.path.string, error: .zip($0.error)) }
        if options.existingItems == .fail, let first = kept.first {
            // Everything else is extracted first, as Disk's `.fail` does; then the first is thrown, or with
            // `stopsOnFirstFailure` off each is a failure.
            guard !options.disk.stopsOnFirstFailure else { throw .disk(.exists(first)) }
            failures += kept.map { ArchiveFailure(path: $0, error: .disk(.exists($0))) }
        }
        return ArchiveSummary(report: result.report, failures: failures)
    }

    @concurrent func list(options _: ArchiveOptions, _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError) {
        for entry in zip.entries {
            let kind: ArchiveEntry.Kind = switch entry.kind {
            case .file: .file
            case .directory: .directory
            case .symlink: .symbolicLink
            }
            body(ArchiveEntry(
                path: entry.path, kind: kind, size: Int(clamping: entry.uncompressedSize), linkTarget: nil, modificationTime: entry.modificationDate
            ))
        }
    }

    /// Every entry checked, each failure reported; a cancellation before the last is thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(ZipError) {
            let failures = if let concurrency = options.zipVerifyConcurrency {
                try await zip.verify(maxConcurrency: concurrency, password: password)
            } else {
                try await zip.verify(password: password)
            }
            return failures.map { ArchiveFailure(path: $0.entry.path, error: .zip($0.error)) }
        } catch {
            throw .zip(error)
        }
    }
}

package extension ArchiveOptions {
    /// The entries NativeZip's verification decompresses at once: ``decoders`` when set, else `nil` (ZIP's own default,
    /// one per active core).
    var zipVerifyConcurrency: Int? { decoders }
}

package extension ZipArchive {
    /// Whether `error` may be a wrong password rather than damage: traditional encryption checks a password against one
    /// byte, so 1 wrong password in 256 passes and decrypts garbage, which then fails its decoding or its CRC ("may
    /// instead be incorrect password", as Info-ZIP says). Only when the failing entry is traditionally encrypted and at
    /// most one file's check byte vouches for `password`: two or more passing (1 in 65,536 for a wrong one) make it
    /// damage, reported as such. (AES's verification value and MAC tell a wrong password apart themselves.)
    ///
    /// A decoder's memory limit (`limitExceeded`: a window or dictionary larger than allowed) is never a wrong
    /// password: the data may be valid, and it's said as itself ("needs more memory to decompress than allowed"), not
    /// asked about again with the right password.
    func mayBeWrongPassword(_ error: ZipError, password: String) -> Bool {
        let name: String
        switch error {
        case .decoding(.limitExceeded, _): return false
        case let .crcMismatch(entry, _, _), let .decoding(_, entry): name = entry
        default: return false
        }
        guard entries.contains(where: { $0.encryption == .traditional && $0.path == name }) else { return false }
        var vouching = 0
        for entry in entries where entry.encryption == .traditional && entry.kind == .file {
            if passwordMatches(password, for: entry) { vouching += 1 }
            if vouching > 1 { return false }
        }
        return true
    }
}
