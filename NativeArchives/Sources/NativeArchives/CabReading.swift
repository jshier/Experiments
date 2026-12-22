import Bytes
import Disk
import NativeCab

/// Microsoft cabinets behind ``ArchiveReading``: NativeCab's archive, a set's cabinets as one, or the cabinet in a Windows program.
struct CabReading: ArchiveReading {
    let archive: CabinetArchive

    var format: ArchiveFormat { .cabinet }
    var knownEntryCount: Int? { archive.entries.count }
    var problems: [ArchiveFailure] {
        archive.problems.map { problem in
            let cabinet: String = switch problem {
            case let .missingCabinet(cabinet, _), let .damagedCabinet(cabinet, _, _): cabinet
            default: ""
            }
            return ArchiveFailure(path: cabinet, error: .cabinet(problem))
        }
    }

    func close() {
        archive.close()
    }

    /// Opens the cabinet at `path` and its set's others; one the caller mapped (a split one's parts, joined) is `file`.
    static func open(_ path: FilePath, file: MappedFile? = nil) throws(ArchiveError) -> Archive.Reader {
        do throws(CabinetError) {
            if let file { return try .cabinet(CabinetArchive(file: file, path: path)) }
            return try .cabinet(CabinetArchive(path: path))
        } catch {
            if case let .unsupportedVersion(major, minor) = error {
                throw .unsupported("“\(path.lastComponent?.string ?? path.string)”, a cabinet of version \(major).\(minor),")
            }
            throw .cabinet(error)
        }
    }

    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var cabinetOptions = options.cabinetOptions
        let chosen = try await chosenEntries(options)
        cabinetOptions.subset = chosen?.subset
        let result = try await rethrowingAsync(as: { ArchiveError.cabinet($0) }) { () throws(CabinetError) in
            try await archive.extract(into: destination, options: cabinetOptions)
        }
        var summary = ArchiveSummary(report: result.report, failures: result.failures.map { ArchiveFailure(path: $0.path.string, error: .cabinet($0.error)) })
        summary.unmatched = chosen?.unmatched ?? []
        return summary
    }

    /// Every folder decoded, each file in a damaged part of one reported; a cancellation before the last folder is thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        try await rethrowingAsync(as: { ArchiveError.cabinet($0) }) { () throws(CabinetError) in
            try await archive.verify(options: options.cabinetOptions).map { ArchiveFailure(path: $0.path.string, error: .cabinet($0.error)) }
        }
    }

    /// The directory's files: each one's index its location.
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        let entries = archive.entries
        var catalog = ArchiveCatalog(reservingCapacity: entries.count)
        catalog.adopt(options)
        for entry in entries {
            catalog.append(
                name: entry.path.utf8, kind: .file, size: entry.size, storedSize: nil, modificationTime: entry.modificationTime, mode: nil,
                linkTarget: nil as [UInt8]?, isEncrypted: false, location: ArchiveItem.Location(primary: entry.index)
            )
        }
        return catalog
    }

    /// Each folder decoded once, up to its last selected file.
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let (catalog, made) = try await request.catalog { () async throws(ArchiveError) in try await self.catalog(options: options) }
        return try IndexedContentRead.run(request, catalog: catalog, madeCatalog: made, options: options, into: &sink, wrap: { error in
            error == .cancelled ? .cancelled : .cabinet(error)
        }) { locations, begin, piece, end throws(CabinetError) in
            try archive.readContents(
                at: locations.map(\.primary), range: request.range, verifies: options.verifies,
                begin: { begin(ArchiveItem.Location(primary: $0)) }, piece: piece,
                end: { end(ArchiveItem.Location(primary: $0), $1) }
            )
        }
    }
}

extension ArchiveOptions {
    /// NativeCab's options from these: Disk's settings, the policies, and the decoders only when ``decoders`` says.
    var cabinetOptions: CabinetExtractionOptions {
        var cabinetOptions = CabinetExtractionOptions(resources: resources)
        cabinetOptions.disk = disk
        cabinetOptions.existingItems = existingItems
        cabinetOptions.leavesProblems = leavesProblems
        if let decoders { cabinetOptions.maxDecoders = decoders }
        return cabinetOptions
    }
}
