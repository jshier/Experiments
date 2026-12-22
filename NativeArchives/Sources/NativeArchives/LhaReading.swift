import Disk
import NativeLha

/// LHA behind ``ArchiveReading``: NativeLha's archive.
struct LhaReading: ArchiveReading {
    let archive: LhaArchive

    var format: ArchiveFormat { .lha }
    var knownEntryCount: Int? { archive.entries.count }
    var problems: [ArchiveFailure] { archive.damage.map { [ArchiveFailure(path: "", error: .lha($0))] } ?? [] }

    func close() {
        archive.close()
    }

    /// Opens the archive at `path`. A file with a method without a decoder fails when it's extracted (the others are).
    /// One the caller mapped (a split one's parts, joined) is `file`, named `path`.
    static func open(_ path: FilePath, file: MappedFile? = nil) throws(ArchiveError) -> Archive.Reader {
        do throws(LhaError) {
            if let file { return try .lha(LhaArchive(file: file, path: path)) }
            return try .lha(LhaArchive(path: path))
        } catch {
            throw .lha(error)
        }
    }

    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var lhaOptions = LhaExtractionOptions()
        lhaOptions.disk = options.disk
        lhaOptions.existingItems = options.existingItems
        lhaOptions.leavesProblems = options.leavesProblems
        let chosen = try await chosenEntries(options)
        lhaOptions.subset = chosen?.subset
        let result: LhaSummary
        do throws(LhaError) {
            result = try await archive.extract(into: destination, options: lhaOptions)
        } catch {
            throw .lha(error)
        }
        var summary = ArchiveSummary(report: result.report, failures: result.failures.map { ArchiveFailure(path: $0.path.string, error: .lha($0.error)) })
        summary.unmatched = chosen?.unmatched ?? []
        return summary
    }

    /// Every file checked, each failure reported; a cancellation before the last is thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(LhaError) {
            return try await archive.verify(workers: options.verificationWorkers).map { ArchiveFailure(path: $0.path, error: .lha($0.error)) }
        } catch {
            throw .lha(error)
        }
    }
}

extension LhaReading {
    /// Each entry as an item; a Mac file's resource fork as another, `NAME/..namedfork/rsrc`, as macOS names it: the entry's
    /// index its location, the fork its secondary (1 for the resource fork).
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        let entries = archive.entries
        var catalog = ArchiveCatalog(reservingCapacity: entries.count)
        catalog.adopt(options)
        for entry in entries {
            let kind: ArchiveItem.Kind = switch entry.kind {
            case .file: .file
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            }
            catalog.append(
                name: entry.path.utf8, kind: kind, size: kind == .file ? entry.size : nil, storedSize: kind == .file ? entry.packedSize : nil,
                modificationTime: entry.modificationTime, mode: entry.mode.map { $0 & UnixMode.permissionsAndSpecial },
                linkTarget: entry.linkTarget.map { Array($0.utf8) }, isEncrypted: false, location: ArchiveItem.Location(primary: entry.index)
            )
            if entry.resourceForkSize > 0 {
                catalog.append(
                    name: Array(entry.path.utf8) + resourceForkSuffix, kind: .file, size: entry.resourceForkSize, storedSize: nil,
                    modificationTime: entry.modificationTime, mode: nil, linkTarget: nil as [UInt8]?, isEncrypted: false,
                    location: .resourceFork(of: entry.index)
                )
            }
        }
        return catalog
    }

    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let (catalog, made) = try await request.catalog { () async throws(ArchiveError) in try await self.catalog(options: options) }
        return try IndexedContentRead.run(request, catalog: catalog, madeCatalog: made, options: options, into: &sink, wrap: { error in
            if case .cancelled = error { .cancelled } else { .lha(error) }
        }) { locations, begin, piece, end throws(LhaError) in
            try archive.readContents(
                of: locations.map { (entry: $0.primary, fork: $0.secondary == 1 ? LhaFork.resource : .data) },
                range: request.range, verifies: options.verifies,
                begin: { begin(ArchiveItem.Location(primary: $0, secondary: $1 == .resource ? 1 : 0)) }, piece: piece,
                end: { end(ArchiveItem.Location(primary: $0, secondary: $1 == .resource ? 1 : 0), $2) }
            )
        }
    }
}
