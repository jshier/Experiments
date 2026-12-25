import Bytes
import BytesCrypto
import Disk

/// Where Disk's writers get files' bytes: each writer decodes its file's forks with its own ``ForkReader`` (one
/// decoder and a 1 MiB buffer, made once per writer and reused), the resource fork to the file's
/// `com.apple.ResourceFork` and the data fork to its contents, each piece written as it's decoded. A fork that fails
/// its CRC fails the file, which Disk then removes.
struct StuffItContentSource: ContentSource {
    typealias Failure = StuffItError

    /// A file's forks, as its header describes them.
    struct Contents: Sendable {
        let entry: Int32
        let resourceFork: StuffItFork?
        let dataFork: StuffItFork?
    }

    let archive: StuffItArchive
    let readers: WriterLocal<ForkReader>
    /// StuffIt X streams several files share, decoded once.
    let solid: SolidStreams
    /// The password's bytes, for encrypted forks.
    let password: SecretBytes?

    /// A source for the files of `subset` (`nil`: every file), which are the only ones that share streams.
    init(archive: StuffItArchive, writers: Int, password: SecretBytes?, subset: EntrySubset?) {
        self.archive = archive
        self.password = password
        let readsWhole = subset == nil
        readers = WriterLocal(writers: writers) { ForkReader(readsWhole: readsWhole) }
        solid = SolidStreams(archive: archive, subset: subset)
    }

    func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<StuffItError>) {
        let slot = readers.slot(writer: output.writerIndex)
        do throws(StuffItError) {
            // Compact Pro checks a file's forks together.
            if archive.format == .compactPro {
                return try await slot.value.decodeFile(resourceFork: contents.resourceFork, dataFork: contents.dataFork, in: archive) {
                    (kind: StuffItFork.Kind, piece: RawSpan) throws(StuffItError) in
                    try await rethrowingAsync(as: StuffItError.disk) { () throws(DiskError) in
                        switch kind {
                        case .resource: try await output.writeResourceFork(piece)
                        case .data: try await output.write(piece)
                        }
                    }
                }
            }
            // The resource fork first, as the archive stores it (Disk takes the forks in either order).
            if let fork = contents.resourceFork {
                try await decode(fork, with: &slot.value) { (piece: RawSpan) throws(StuffItError) in
                    try await rethrowingAsync(as: StuffItError.disk) { () throws(DiskError) in try await output.writeResourceFork(piece) }
                }
            }
            if let fork = contents.dataFork {
                try await decode(fork, with: &slot.value) { (piece: RawSpan) throws(StuffItError) in
                    try await rethrowingAsync(as: StuffItError.disk) { () throws(DiskError) in try await output.write(piece) }
                }
            }
        } catch {
            if case let .disk(error) = error { throw .disk(error) }
            // Named only on failure: the path is made from the headers.
            throw .source(error.named(archive.entries[Int(contents.entry)].path))
        }
    }

    /// A fork's bytes: a slice of its stream when the stream is shared (``SolidStreams``), else decoded by `reader`.
    /// Inlined, so a fork that isn't shared costs `write` no other frame.
    @inline(__always)
    nonisolated(nonsending) func decode(
        _ fork: StuffItFork, with reader: inout ForkReader, _ body: (RawSpan) async throws(StuffItError) -> Void
    ) async throws(StuffItError) {
        guard solid.isShared(fork) else { return try await reader.decode(fork, of: "", in: archive, password: password, body) }
        try await decodeShared(fork, with: &reader, body)
    }

    /// A fork of a shared stream: its slice of the stream, decoded once.
    nonisolated(nonsending) func decodeShared(
        _ fork: StuffItFork, with reader: inout ForkReader, _ body: (RawSpan) async throws(StuffItError) -> Void
    ) async throws(StuffItError) {
        guard let decoded = await solid.decoded(for: fork, in: archive, reader: &reader, password: password) else {
            return try await reader.decode(fork, of: "", in: archive, password: password, body)
        }
        // As the fork decoded alone: whole if it ends before the stream's error, or where an error short of the stream's
        // end stopped it (a CRC is checked only at the end).
        let end = fork.offset + fork.size
        let streamSize = archive.streams[Int(fork.stream)].size
        guard decoded.error == nil || end < decoded.count || (end == decoded.count && decoded.count < streamSize) else {
            throw decoded.error ?? .truncated("the data of ''")
        }
        guard end <= decoded.count, let base = unsafe decoded.base else { throw .truncated("the data of ''") }
        var start = fork.offset
        while start < end {
            let count = min(end - start, ForkReader.pieceSize)
            // Unsafe: a view of the stream's decoded bytes. Safe: within what was decoded; freed only after this file's
            // release, which follows this call.
            try await body(unsafe RawSpan(_unsafeStart: base + start, byteCount: count))
            start += count
        }
    }

    func release(_ contents: Contents) {
        solid.release((contents.resourceFork, contents.dataFork))
    }
}
