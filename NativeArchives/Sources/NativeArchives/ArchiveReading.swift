package import Disk

/// One format's extraction, listing, and verification behind ``Archive``: each format's adapter (`ZipReading`,
/// `RarReading`, …) holds its reader and maps its options, results, and errors to the archive layer's. ``Archive``'s
/// ``Archive/reading`` is the one switch over its ``Archive/Reader``; opening stays a switch on ``ArchiveFormat``
/// (``Archive/open(at:credentials:)``), since it takes credentials and makes the reader.
///
/// A new format adds its ``Archive/Reader`` case, its arm in ``Archive/reading``, an adapter, its arm in
/// ``Archive/open(at:credentials:)``, its ``ArchiveFormat``, and its ``ArchiveError`` case.
package protocol ArchiveReading: Sendable {
    /// The format, as detected (a tar or cpio inside a compressed file is that archive).
    var format: ArchiveFormat { get }

    /// How many entries the archive holds, where opening it read them (a ZIP's central directory, a 7z or RAR header, a
    /// single compressed or encoded file), else `nil` (the Apple formats and streams list theirs only as they're read).
    var knownEntryCount: Int? { get }

    /// What's wrong with the archive itself, known once it's open, whatever becomes of its entries: a set's missing or damaged
    /// volumes, a header that can't be read and hides what follows. Extracting and verifying report these too; listing has
    /// only this. Each is named for the file it's about (empty: the archive).
    var problems: [ArchiveFailure] { get }

    /// Closes what the reader keeps open (the Apple formats' descriptor). Safe to call more than once.
    func close()

    /// Extracts everything into `destination`, with ``ArchiveOptions/disk`` as the format's Disk settings.
    @concurrent func extract(into destination: Destination, options: ArchiveOptions) async throws(ArchiveError) -> ArchiveSummary

    /// Reads everything and checks it, writing nothing: see ``Archive/verify(options:)``.
    @concurrent func verify(options: ArchiveOptions) async throws(ArchiveError) -> [ArchiveFailure]

    /// Every entry, its metadata, and where its data is: see ``Archive/catalog(options:)``.
    @concurrent func catalog(options: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog

    /// The contents `request` asks for, into `sink`: see ``Archive/read(_:options:into:)``.
    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _ request: ContentRequest, options: ContentOptions, into sink: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult
}

extension ArchiveReading {
    var knownEntryCount: Int? { nil }
    var problems: [ArchiveFailure] { [] }

    // The formats whose contents API isn't written yet (the plan's phases 1 and 2 replace each).

    @concurrent func catalog(options _: ContentOptions) async throws(ArchiveError) -> ArchiveCatalog {
        throw .unsupported("Reading the contents of \(format) archives")
    }

    @concurrent func read<Sink: ContentSink & ~Copyable>(
        _: ContentRequest, options _: ContentOptions, into _: inout Sink
    ) async throws(ArchiveError) -> ContentReadResult {
        throw .unsupported("Reading the contents of \(format) archives")
    }
}
