import Disk
import NativeRar

/// RAR behind ``ArchiveReading``: NativeRar's archive, any volume of a set opened as the set.
struct RarReading: ArchiveReading {
    let archive: RarArchive

    var format: ArchiveFormat { .rar }
    var knownEntryCount: Int? { archive.entries.count }
    var problems: [ArchiveFailure] { archive.problems.map { ArchiveFailure(path: "", error: .rar($0)) } }

    func close() {
        archive.close()
    }

    /// Opens the set of the volume at `path` (every volume found and read), with the password if there's one, as
    /// ``SevenZipReading`` opens 7z: encrypted headers need it to open (a wrong one fails their check); encrypted data
    /// alone opens without one, and is asked for before anything is extracted, checked by `checkPassword()` (RAR5's
    /// check value, or the smallest encrypted file decoded). What this reader can't read is
    /// ``ArchiveError/unsupported(_:)``: formats newer than RAR5.
    ///
    /// - Parameter file: The archive's mapping, for one joined from parts (`path` then only names it).
    static func open(_ path: FilePath, file: MappedFile? = nil, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive.Reader {
        let name = path.lastComponent?.string ?? path.string
        let password = credentials[.password]
        let archive: RarArchive
        do throws(RarError) {
            if let file {
                archive = try RarArchive(file: file, path: path, password: password)
            } else {
                archive = try RarArchive(path: path, password: password)
            }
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
        var rarOptions = options.rarOptions
        let chosen = try await chosenEntries(options)
        if let chosen {
            // RAR's own sources: file copies (files in the catalog) as well as hard links.
            rarOptions.subset = EntrySubset(selected: chosen.selected, sources: archive.linkSources(of: chosen.selected))
        }
        let result: RarSummary
        do throws(RarError) {
            result = try await archive.extract(into: destination, options: rarOptions)
        } catch {
            if error.isPasswordFailure, archive.hasEncryptedData, !archive.needsPassword {
                throw .credential(CredentialRequest(kind: .password, isRetry: true))
            }
            throw .rar(error)
        }
        var summary = ArchiveSummary(report: result.report, failures: result.failures.map { ArchiveFailure(path: $0.path.string, error: .rar($0.error)) })
        summary.unmatched = chosen?.unmatched ?? []
        // NativeRar leaves the archive's own problems to its caller: thrown after what could be extracted, or recorded.
        if !options.leavesProblems, let problem = archive.problems.first {
            if options.disk.stopsOnFirstFailure { throw .rar(problem) }
            summary.failures += problems
        }
        return summary
    }

    /// Every file checked, each failure reported; a cancellation before the last is thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(RarError) {
            return try await archive.verify(options: options.rarOptions).map { ArchiveFailure(path: $0.path.string, error: .rar($0.error)) } + problems
        } catch {
            throw .rar(error)
        }
    }
}

package extension ArchiveOptions {
    /// NativeRar's options from these: Disk's settings, the policies, and the decoders only when ``decoders`` says
    /// (else RAR's own default). The password is the archive's.
    var rarOptions: RarExtractionOptions {
        var rarOptions = RarExtractionOptions(resources: resources)
        rarOptions.disk = disk
        rarOptions.existingItems = existingItems
        rarOptions.keepsSpecialBits = keepsSpecialBits
        rarOptions.restoresOwnership = restoresOwnership
        if let decoders { rarOptions.maxDecoders = decoders }
        return rarOptions
    }
}

extension RarReading {
    /// The catalog's entries, as items: each entry's index its location; a copy of an earlier file is a file (its
    /// contents are its source's), a hard link names its target.
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        let entries = archive.entries
        var catalog = ArchiveCatalog(reservingCapacity: entries.count)
        catalog.adopt(options)
        for entry in entries {
            let kind: ArchiveItem.Kind = switch entry.kind {
            case .file, .fileCopy: .file
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            case .hardLink: .hardLink
            }
            catalog.append(
                name: entry.path.utf8, kind: kind, size: entry.size.map { Int(clamping: $0) }, storedSize: Int(clamping: entry.packedSize),
                modificationTime: entry.modificationTime, mode: entry.mode, linkTarget: entry.linkTarget.map { Array($0.utf8) },
                isEncrypted: entry.isEncrypted, location: ArchiveItem.Location(primary: entry.index)
            )
        }
        return catalog
    }

    /// Each solid stream decoded once, up to its last selected file; copies from their source's one pass.
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let (catalog, made) = try await request.catalog { () async throws(ArchiveError) in try await self.catalog(options: options) }
        let archive = archive
        return try IndexedContentRead.run(request, catalog: catalog, madeCatalog: made, options: options, into: &sink, wrap: { error in
            // RAR 1.5–4.x can't tell a wrong password from damage before decoding: as extraction, ask again.
            if error.isPasswordFailure, archive.hasEncryptedData, !archive.needsPassword {
                return .credential(CredentialRequest(kind: .password, isRetry: true))
            }
            return switch error {
            case .passwordRequired: .credential(CredentialRequest(kind: .password))
            case .cancelled: .cancelled
            default: .rar(error)
            }
        }) { locations, begin, piece, end throws(RarError) in
            try archive.readContents(
                at: locations.map(\.primary), range: request.range, verifies: options.verifies,
                begin: { begin(ArchiveItem.Location(primary: $0)) }, piece: piece,
                end: { end(ArchiveItem.Location(primary: $0), $1) }
            )
        }
    }
}
