import Disk
import Native7z

/// 7z behind ``ArchiveReading``: Native7z's archive, with the password it was opened with (if it's encrypted).
struct SevenZipReading: ArchiveReading {
    let archive: SevenZipArchive
    let password: String?

    var format: ArchiveFormat { .sevenZip }
    var knownEntryCount: Int? { archive.entries.count }

    func close() {
        archive.close()
    }

    /// Opens `path`: an encrypted header needs the password to open (a wrong one fails its decoding or CRC); encrypted
    /// data alone opens without one, and is asked for before anything is extracted, checked against the first
    /// encrypted folder.
    ///
    /// - Parameter volumes: The set `path` is one of, if it's been found.
    static func open(_ path: FilePath, volumes: SplitParts? = nil, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive.Reader {
        let password = credentials[.password]
        let archive: SevenZipArchive
        do throws(SevenZipError) {
            if let volumes {
                archive = try SevenZipArchive(path: path, volumes: volumes, password: password)
            } else {
                archive = try SevenZipArchive(path: path, password: password)
            }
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
        let chosen = try await chosenEntries(options)
        sevenZipOptions.subset = chosen?.subset
        let result: SevenZipSummary
        do throws(SevenZipError) {
            result = try await archive.extract(into: destination, options: sevenZipOptions)
        } catch {
            if error.isPasswordFailure, password != nil { throw .credential(CredentialRequest(kind: .password, isRetry: true)) }
            throw .sevenZip(error)
        }
        var summary = ArchiveSummary(report: result.report, failures: result.failures.map { ArchiveFailure(path: $0.path.string, error: .sevenZip($0.error)) })
        summary.unmatched = chosen?.unmatched ?? []
        return summary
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
        var sevenZipOptions = SevenZipExtractionOptions(resources: resources)
        sevenZipOptions.disk = disk
        sevenZipOptions.existingItems = existingItems
        sevenZipOptions.keepsSpecialBits = keepsSpecialBits
        if let decoders { sevenZipOptions.maxDecoders = decoders }
        return sevenZipOptions
    }
}

extension SevenZipReading {
    /// The header's entries, as items: each entry's index its location. A link's target is its data (read with its
    /// contents), not recorded here: reading it would decode its folder.
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        let entries = archive.entries
        var catalog = ArchiveCatalog(reservingCapacity: entries.count)
        catalog.adopt(options)
        for entry in entries {
            let kind: ArchiveItem.Kind = switch entry.kind {
            case .file: entry.isAnti ? .other : .file
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            }
            catalog.append(
                name: entry.path.utf8, kind: kind, size: Int(clamping: entry.size), storedSize: nil,
                modificationTime: entry.modificationTime, mode: entry.mode, linkTarget: nil as [UInt8]?, isEncrypted: entry.isEncrypted,
                location: ArchiveItem.Location(primary: entry.index)
            )
        }
        return catalog
    }

    /// Each folder decoded once, up to its last selected entry.
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let (catalog, made) = try await request.catalog { () async throws(ArchiveError) in try await self.catalog(options: options) }
        return try IndexedContentRead.run(request, catalog: catalog, madeCatalog: made, options: options, into: &sink, wrap: Self.wrap) {
            locations, begin, piece, end throws(SevenZipError) in
            try archive.readContents(
                at: locations.map(\.primary), range: request.range, verifies: options.verifies,
                begin: { begin(ArchiveItem.Location(primary: $0)) }, piece: piece,
                end: { end(ArchiveItem.Location(primary: $0), $1) }
            )
        }
    }

    /// Native7z's error as the archive layer's: a password asked for, as opening does.
    static func wrap(_ error: SevenZipError) -> ArchiveError {
        switch error {
        case .passwordRequired: .credential(CredentialRequest(kind: .password))
        case .incorrectPassword: .credential(CredentialRequest(kind: .password, isRetry: true))
        case .cancelled: .cancelled
        default: .sevenZip(error)
        }
    }
}
