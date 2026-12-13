import Disk
import NativeMacEncodings
import NativeStuffIt
import System

/// StuffIt behind ``ArchiveReading``: NativeStuffIt's archive (the classic, StuffIt 5, and StuffIt X containers).
struct StuffItReading: ArchiveReading {
    let archive: StuffItArchive
    /// The password it was opened with, if it has encrypted forks.
    let password: String?

    var format: ArchiveFormat { .stuffIt }

    func close() {
        archive.close()
    }

    /// Opens the archive at `path`. Formats this can't read (StuffIt X catalogs without their decoder, `StuffIt?`) are
    /// ``ArchiveError/unsupported(_:)``, not damage; an entry with a method without a decoder, or encrypted, fails when
    /// it's extracted (the others are extracted).
    static func open(_ path: FilePath, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive.Reader {
        let name = path.lastComponent?.string ?? path.string
        let archive: StuffItArchive
        do throws(StuffItError) {
            archive = try StuffItArchive(path: path)
        } catch {
            if case let .unsupportedFormat(format) = error { throw .unsupported("“\(name)”, a \(format) archive,") }
            throw .stuffIt(error)
        }
        return try .stuffIt(archive, password: password(for: archive, credentials: credentials))
    }

    /// A StuffIt archive wrapped in a Mac encoding (`.sit.hqx`, `.sit.bin`, `.sea.bin`, an AppleSingle `.sit`), opened
    /// as the archive, as StuffIt Expander reads one: MacBinary's and AppleSingle's in place, BinHex's decoded into an
    /// unlinked temporary file. `nil` when the wrapped file isn't an archive this reads (damaged headers, a format this
    /// refuses, anything else): the wrapper is extracted instead, giving the file inside.
    ///
    /// - Throws: ``ArchiveError/cancelled`` if cancelled while BinHex decodes; ``ArchiveError/macEncoding(_:)`` when
    ///   the temporary file can't be written or mapped (no space): the wrapper would fail the same way.
    static func openWrapped(in file: MacEncodedFile, path: FilePath, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive.Reader? {
        // StuffIt 5's signature is the longest: 80 bytes.
        guard let prefix = try? file.dataForkPrefix(100), StuffItArchive.hasMagic(prefix.span.bytes) else { return nil }
        let wrapped: MacEncodedFile.WrappedFile?
        do throws(MacEncodingError) {
            wrapped = try file.dataForkMapping()
        } catch {
            switch error {
            case .cancelled:
                file.close()
                throw .cancelled
            case .disk:
                file.close()
                throw .macEncoding(error)
            default: return nil // Damaged encoding: the wrapper's extraction says so.
            }
        }
        // The wrapper's resource fork: a classic archive's `MKey`, which its encrypted forks need.
        guard let wrapped,
              let archive = try? StuffItArchive(file: wrapped.file, range: wrapped.range, path: path, resourceFork: wrapped.resourceFork)
        else { return nil }
        file.close()
        return try .stuffIt(archive, password: password(for: archive, credentials: credentials))
    }

    /// The password an archive with encrypted forks needs, checked before anything is extracted: StuffIt 5's hash, or
    /// the classic verifier. `nil` when nothing is encrypted, or when nothing can check it (encryption this can't
    /// decrypt: those forks fail as they're extracted, the others are written).
    ///
    /// - Throws: ``ArchiveError/credential(_:)`` without a password, or (``CredentialRequest/isRetry``) a wrong one.
    static func password(for archive: StuffItArchive, credentials: ArchiveCredentials) throws(ArchiveError) -> String? {
        guard archive.hasEncryptedForks, archive.passwordMatches("") != nil else { return nil }
        guard let password = credentials[.password] else { throw .credential(CredentialRequest(kind: .password)) }
        guard archive.passwordMatches(password) == true else { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
        return password
    }

    /// Disk's report as the summary: forks and Finder information as the archive stores them, folders' last.
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var stuffItOptions = StuffItExtractionOptions()
        stuffItOptions.disk = options.disk
        stuffItOptions.existingItems = options.existingItems
        stuffItOptions.password = password
        let result: StuffItSummary
        do throws(StuffItError) {
            result = try await archive.extract(into: destination, options: stuffItOptions)
        } catch {
            throw .stuffIt(error)
        }
        return ArchiveSummary(report: result.report, failures: result.failures.map { ArchiveFailure(path: $0.path.string, error: .stuffIt($0.error)) })
    }

    /// Files' sizes are their data forks'.
    @concurrent func list(options _: ArchiveOptions, _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError) {
        for entry in archive.entries {
            let time = entry.modificationTime.map { ArchiveEntry.date(seconds: $0.seconds, nanoseconds: $0.nanoseconds) }
            let kind: ArchiveEntry.Kind = switch entry.kind {
            case .file: .file
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            }
            body(ArchiveEntry(
                path: entry.path, kind: kind, size: entry.kind == .file ? entry.dataFork?.size ?? 0 : 0, linkTarget: nil,
                modificationTime: time
            ))
        }
    }

    /// Every fork checked, each failure reported; a cancellation before the last is thrown.
    @concurrent func verify(options _: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(StuffItError) {
            return try await archive.verify(password: password).map { ArchiveFailure(path: $0.path, error: .stuffIt($0.error)) }
        } catch {
            throw .stuffIt(error)
        }
    }
}
