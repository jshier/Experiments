import Bytes
import Disk
import NativeMacEncodings
import NativeStuffIt

/// StuffIt behind ``ArchiveReading``: NativeStuffIt's archive (the classic, StuffIt 5, StuffIt X, and Compact Pro containers).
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
    ///
    /// - Parameter file: The archive's mapping, for one joined from parts (`path` then only names it).
    static func open(_ path: FilePath, file: MappedFile? = nil, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive.Reader {
        let name = path.lastComponent?.string ?? path.string
        let archive: StuffItArchive
        do throws(StuffItError) {
            if let file {
                archive = try StuffItArchive(file: file, range: 0..<file.count, path: path)
            } else {
                archive = try StuffItArchive(path: path)
            }
        } catch {
            if case let .unsupportedFormat(format) = error { throw .unsupported("“\(name)”, a \(format) archive,") }
            // Another program's `.cpt` (Corel Photo-Paint's) is no archive at all. (One joined from parts may be damaged: its error says so.)
            if file == nil, error == .notAStuffItArchive, path.extension?.lowercased() == "cpt" { throw .unrecognizedFormat(name) }
            throw .stuffIt(error)
        }
        return try .stuffIt(archive, password: password(for: archive, credentials: credentials))
    }

    /// Whether a Mac-encoded file's data fork, starting with `head` and `size` bytes long, could be an archive this reads.
    static func mayHoldArchive(_ head: RawSpan, size: Int) -> Bool {
        StuffItArchive.hasMagic(head) || StuffItArchive.mayBeCompactPro(head, size: size)
    }

    /// A StuffIt archive wrapped in a Mac encoding (`.sit.hqx`, `.cpt.hqx`, `.sit.bin`, `.sea.bin`, an AppleSingle `.sit`), opened
    /// as the archive, as StuffIt Expander reads one: MacBinary's and AppleSingle's in place, BinHex's decoded into an
    /// unlinked temporary file. `nil` when the wrapped file isn't an archive this reads (damaged headers, a format this
    /// refuses, anything else): the wrapper is extracted instead, giving the file inside.
    ///
    /// - Throws: ``ArchiveError/cancelled`` if cancelled while BinHex decodes; ``ArchiveError/macEncoding(_:)`` when
    ///   the temporary file can't be written or mapped (no space): the wrapper would fail the same way.
    static func openWrapped(in file: MacEncodedFile, path: FilePath, credentials: ArchiveCredentials) throws(ArchiveError) -> Archive.Reader? {
        // StuffIt 5's signature is the longest: 80 bytes. Compact Pro's is in the archive's directory: tried once decoded, below.
        guard let prefix = try? file.dataForkPrefix(100), mayHoldArchive(prefix.span.bytes, size: file.files.first?.dataForkSize ?? .max) else { return nil }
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

    /// What to say of a MacBinary file cut short, `error`, whose data fork starts as a Compact Pro archive: that's what the user has.
    static func truncation(of path: FilePath, _ encoding: MacEncodingFormat, _ error: MacEncodingError) -> ArchiveError? {
        guard case .truncated = error, case .macBinary = encoding, let file = try? MappedFile(path: path),
              let size = try? file.bytes.read(Byte4.self, .bigEndian, at: 83), file.count > 136,
              StuffItArchive.mayBeCompactPro(file.bytes.extracting(128...), size: Int(size)) else { return nil }
        return .stuffIt(.truncated("the Compact Pro archive in its MacBinary file"))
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
        let chosen = try await chosenEntries(options)
        stuffItOptions.subset = chosen?.subset
        let result: StuffItSummary
        do throws(StuffItError) {
            result = try await archive.extract(into: destination, options: stuffItOptions)
        } catch {
            throw .stuffIt(error)
        }
        var summary = ArchiveSummary(report: result.report, failures: result.failures.map { ArchiveFailure(path: $0.path.string, error: .stuffIt($0.error)) })
        summary.unmatched = chosen?.unmatched ?? []
        return summary
    }

    /// Every fork checked, each failure reported; a cancellation before the last is thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(StuffItError) {
            return try await archive.verify(workers: options.verificationWorkers, password: password).map { ArchiveFailure(path: $0.path, error: .stuffIt($0.error)) }
        } catch {
            throw .stuffIt(error)
        }
    }
}

extension StuffItReading {
    /// Each entry's data fork as an item, then its resource fork (where it has one) as `NAME/..namedfork/rsrc`, as
    /// macOS names it: each entry's index its location, the fork its secondary (1 for the resource fork).
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        let entries = archive.entries
        var catalog = ArchiveCatalog(reservingCapacity: entries.count * 2)
        catalog.adopt(options)
        for entry in entries {
            let kind: ArchiveItem.Kind = switch entry.kind {
            case .file: .file
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            }
            catalog.append(
                name: entry.path.utf8, kind: kind, size: entry.dataFork?.size, storedSize: entry.dataFork?.packedSize,
                modificationTime: entry.modificationTime, mode: nil, linkTarget: nil as [UInt8]?, isEncrypted: entry.isEncrypted,
                location: ArchiveItem.Location(primary: entry.index)
            )
            if entry.kind == .file, let fork = entry.resourceFork {
                catalog.append(
                    name: Array(entry.path.utf8) + resourceForkSuffix, kind: .file, size: fork.size, storedSize: fork.packedSize,
                    modificationTime: entry.modificationTime, mode: nil, linkTarget: nil as [UInt8]?, isEncrypted: fork.isEncrypted,
                    location: .resourceFork(of: entry.index)
                )
            }
        }
        return catalog
    }

    /// Each fork decoded alone, a StuffIt X stream once up to its last selected fork.
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let (catalog, made) = try await request.catalog { () async throws(ArchiveError) in try await self.catalog(options: options) }
        return try IndexedContentRead.run(request, catalog: catalog, madeCatalog: made, options: options, into: &sink, wrap: { error in
            switch error {
            case .passwordRequired: .credential(CredentialRequest(kind: .password))
            case .incorrectPassword: .credential(CredentialRequest(kind: .password, isRetry: true))
            case .cancelled: .cancelled
            default: .stuffIt(error)
            }
        }) { locations, begin, piece, end throws(StuffItError) in
            try archive.readContents(
                of: locations.map { (entry: $0.primary, fork: $0.secondary == 1 ? StuffItFork.Kind.resource : .data) },
                range: request.range, verifies: options.verifies, password: password,
                begin: { begin(ArchiveItem.Location(primary: $0, secondary: $1 == .resource ? 1 : 0)) }, piece: piece,
                end: { end(ArchiveItem.Location(primary: $0, secondary: $1 == .resource ? 1 : 0), $2) }
            )
        }
    }
}
