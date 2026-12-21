import Disk
import NativeMacEncodings

/// The classic Mac encodings behind ``ArchiveReading``: NativeMacEncodings' file (MacBinary, BinHex, uuencode,
/// AppleSingle).
struct MacEncodedReading: ArchiveReading {
    let file: MacEncodedFile

    var format: ArchiveFormat { .macEncoded(file.format) }
    var knownEntryCount: Int? { 1 }

    func close() {
        file.close()
    }

    /// Its report as the summary: the files' data forks as its bytes (resource forks are attributes).
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var macOptions = MacEncodingOptions()
        macOptions.disk = options.disk
        macOptions.existingItems = options.existingItems
        macOptions.archiveUtility = options.archiveUtility
        let result: MacEncodingSummary
        do throws(MacEncodingError) {
            result = try await file.extract(into: destination, options: macOptions)
        } catch {
            throw .macEncoding(error)
        }
        let failures = result.report.failures.map { failure in
            switch failure.error {
            case let .disk(error): ArchiveFailure(path: failure.path, error: .disk(error))
            }
        }
        var summary = ArchiveSummary(report: result.report, failures: failures)
        summary.entries = result.report.files
        summary.fileBytes = result.dataForkBytes
        return summary
    }

    /// The first failure is thrown.
    @concurrent func verify(options _: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(MacEncodingError) {
            _ = try await file.verify()
        } catch {
            throw .macEncoding(error)
        }
        return []
    }
}

extension MacEncodedReading {
    /// Each file's data fork, then its resource fork (where it has one) as `NAME/..namedfork/rsrc`, as macOS names it.
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        var catalog = ArchiveCatalog(reservingCapacity: file.files.count * 2)
        catalog.adopt(options)
        for (index, item) in file.files.enumerated() {
            catalog.append(
                name: item.name.utf8, kind: .file, size: item.dataForkSize, storedSize: nil, modificationTime: item.modificationDate,
                mode: item.mode, linkTarget: nil as [UInt8]?, isEncrypted: false, location: ArchiveItem.Location(primary: index)
            )
            if item.resourceForkSize > 0 {
                catalog.append(
                    name: Array(item.name.utf8) + resourceForkSuffix, kind: .file, size: item.resourceForkSize, storedSize: nil,
                    modificationTime: item.modificationDate, mode: item.mode, linkTarget: nil as [UInt8]?, isEncrypted: false,
                    location: .resourceFork(of: index)
                )
            }
        }
        return catalog
    }

    /// Mapped forks as spans of the file; encoded ones decoded, from where the fork starts.
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let (catalog, made) = try await request.catalog { () async throws(ArchiveError) in try await self.catalog(options: options) }
        return try IndexedContentRead.run(request, catalog: catalog, madeCatalog: made, options: options, into: &sink, wrap: { error in
            error == .cancelled ? .cancelled : .macEncoding(error)
        }) { locations, begin, piece, end throws(MacEncodingError) in
            try file.readContents(
                of: locations.map { (file: $0.primary, fork: $0.secondary == 1 ? MacFork.resource : .data) }, range: request.range,
                verifies: options.verifies,
                begin: { begin(ArchiveItem.Location(primary: $0, secondary: $1 == .resource ? 1 : 0)) }, piece: piece,
                end: { end(ArchiveItem.Location(primary: $0, secondary: $1 == .resource ? 1 : 0), $2) }
            )
        }
    }
}
