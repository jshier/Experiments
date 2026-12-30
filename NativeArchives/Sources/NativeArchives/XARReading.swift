import Bytes
import Disk
import NativeAEA

/// A plain XAR archive (`xar`'s, bsdtar's) behind ``ArchiveReading``: NativeAEA's `XARArchive`. Also a package's
/// members, less its payloads (``CompositeReading``).
struct XARReading: ArchiveReading {
    let archive: XARArchive

    var format: ArchiveFormat { .xar }

    func close() {
        archive.close()
    }

    /// Opens the archive at `path`. A member with an encoding without a decoder fails when it's extracted (the others are extracted).
    ///
    /// - Parameter file: The archive's mapping, for one joined from parts (`path` then only names it).
    static func open(_ path: FilePath, file: MappedFile? = nil) throws(ArchiveError) -> Archive.Reader {
        let name = path.lastComponent?.string ?? path.string
        do throws(XARError) {
            if let file { return try .xar(XARArchive(file: file, path: path)) }
            return try .xar(XARArchive(path: path))
        } catch {
            throw ArchiveError(opening: error, named: name)
        }
    }

    /// What's outside this reader's checks: members whose checksums are all in styles it doesn't compute.
    static func uncheckedMembers(of archive: XARArchive) -> String? {
        uncheckedMembers(archive.uncheckedMembers)
    }

    static func uncheckedMembers(_ members: (count: Int, style: String)) -> String? {
        let (count, style) = members
        guard count > 0 else { return nil }
        return "\(count == 1 ? "the checksum of 1 member isn't" : "the checksums of \(count) members aren't") of a kind this checks (\(style)): only decoded and measured"
    }

    /// Disk's report as the summary: members with their modes, attributes, flags, and times as the TOC gives them.
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var xarOptions = XARExtractionOptions(resources: options.resources)
        xarOptions.decoders = options.decoders
        xarOptions.disk = options.disk
        xarOptions.existingItems = options.existingItems
        xarOptions.restoresOwnership = options.restoresOwnership
        xarOptions.keepsSpecialBits = options.keepsSpecialBits
        let chosen = try await chosenEntries(options)
        xarOptions.subset = chosen?.subset
        let result: XARSummary
        do throws(XARError) {
            result = try await archive.extract(into: destination, options: xarOptions)
        } catch {
            throw .xar(error)
        }
        var summary = ArchiveSummary(report: result.report, failures: result.failures.map { ArchiveFailure(path: $0.path, error: .xar($0.error)) })
        summary.unmatched = chosen?.unmatched ?? []
        return summary
    }

    /// Every member's data and attributes checked, each failure reported; a cancellation before the last is thrown.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(XARError) {
            return try await archive.verify(workers: options.verificationWorkers, resources: options.resources).map { ArchiveFailure(path: $0.path, error: .xar($0.error)) }
        } catch {
            throw .xar(error)
        }
    }
}

extension XARReading {
    /// The TOC's members, as items: each member's place in the TOC its location.
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        var catalog = ArchiveCatalog()
        catalog.adopt(options)
        archive.forEachEntry { entry in
            let kind: ArchiveItem.Kind = switch entry.kind {
            case .file: .file
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            case .hardLink: .hardLink
            case .fifo, .characterDevice, .blockDevice, .socket, .other: .other
            }
            catalog.append(
                name: entry.path.utf8, kind: kind, size: entry.size, storedSize: nil,
                modificationTime: entry.modificationTime.map { Timestamp(seconds: $0) }, mode: entry.mode,
                linkTarget: entry.linkTarget.map { Array($0.utf8) }, isEncrypted: false, location: ArchiveItem.Location(primary: entry.index)
            )
        }
        return catalog
    }

    /// Each member decoded alone from the heap, with its checksum.
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        let (catalog, made) = try await request.catalog { () async throws(ArchiveError) in try await self.catalog(options: options) }
        return try IndexedContentRead.run(request, catalog: catalog, madeCatalog: made, options: options, into: &sink, wrap: { error in
            if case .cancelled = error { return .cancelled }
            return .xar(error)
        }) { locations, begin, piece, end throws(XARError) in
            try archive.readContents(
                at: locations.map(\.primary), range: request.range, verifies: options.verifies,
                begin: { begin(ArchiveItem.Location(primary: $0)) }, piece: piece,
                end: { end(ArchiveItem.Location(primary: $0), $1) }
            )
        }
    }
}
