import Disk
import NativeAEA
import System

/// A plain XAR archive (`xar`'s, bsdtar's) behind ``ArchiveReading``: NativeAEA's `XARArchive`. A `.pkg` or `.mpkg`
/// (a XAR archive of an installer's payloads, scripts, and signature) is recognized and not read.
struct XARReading: ArchiveReading {
    let archive: XARArchive

    var format: ArchiveFormat { .xar }

    func close() {
        archive.close()
    }

    /// Opens the archive at `path`. An installer package (`.pkg`, `.mpkg`) is ``ArchiveError/unsupported(_:)``;
    /// a member with an encoding without a decoder fails when it's extracted (the others are extracted).
    static func open(_ path: FilePath) throws(ArchiveError) -> Archive.Reader {
        let name = path.lastComponent?.string ?? path.string
        if let ext = path.extension?.lowercased(), ext == "pkg" || ext == "mpkg" {
            throw .unsupported("“\(name)”, an installer package,")
        }
        do throws(XARError) {
            return try .xar(XARArchive(path: path))
        } catch {
            if case let .unsupportedVersion(version) = error { throw .unsupported("“\(name)”, a XAR archive of version \(version),") }
            throw .xar(error)
        }
    }

    /// Disk's report as the summary: members with their modes, attributes, flags, and times as the TOC gives them.
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary {
        var xarOptions = XARExtractionOptions()
        xarOptions.disk = options.disk
        xarOptions.existingItems = options.existingItems
        xarOptions.restoresOwnership = options.restoresOwnership
        xarOptions.keepsSpecialBits = options.keepsSpecialBits
        let result: XARSummary
        do throws(XARError) {
            result = try await archive.extract(into: destination, options: xarOptions)
        } catch {
            throw .xar(error)
        }
        return ArchiveSummary(report: result.report, failures: result.failures.map { ArchiveFailure(path: $0.path, error: .xar($0.error)) })
    }

    @concurrent func list(options _: ArchiveOptions, _ body: @escaping (ArchiveEntry) -> Void) async throws(ArchiveError) {
        // One entry at a time: an array of every path could be far larger than the TOC.
        archive.forEachEntry { entry in
            let kind: ArchiveEntry.Kind = switch entry.kind {
            case .file: .file
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            case .hardLink: .hardLink
            case .fifo, .characterDevice, .blockDevice, .socket, .other: .other
            }
            body(ArchiveEntry(
                path: entry.path, kind: kind, size: entry.size, linkTarget: entry.linkTarget,
                modificationTime: entry.modificationTime.map { ArchiveEntry.date(seconds: $0, nanoseconds: 0) }
            ))
        }
    }

    /// Every member's data and attributes checked, each failure reported; a cancellation before the last is thrown.
    @concurrent func verify(options _: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure] {
        do throws(XARError) {
            return try await archive.verify().map { ArchiveFailure(path: $0.path, error: .xar($0.error)) }
        } catch {
            throw .xar(error)
        }
    }
}
