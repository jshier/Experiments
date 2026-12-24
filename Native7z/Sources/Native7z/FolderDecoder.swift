internal import Bytes
internal import BytesCompression
internal import BytesCrypto
internal import Disk

/// Decodes folders: wires each folder's coder graph from coder objects it keeps (their decoders' windows and buffers
/// made once, reused by every later folder of the same shape) to the mapped archive's pack streams.
///
/// One per decoding task: a writer's, a folder worker's, or a listing's.
final class FolderDecoder {
    private let archive: ArchiveStorage
    private let readsWhole: Bool
    /// Coders by their position in the folder.
    private var coders: [CoderObject] = []

    private enum CoderObject {
        case copy(CopyStream)
        case decoder(DecoderStream)
        case brotli(BrotliStream)
        case filter(FilterStream)
        case aes(AESStream)
        case bcj2(BCJ2Stream)

        var stream: any ByteStream {
            switch self {
            case let .copy(stream): stream
            case let .decoder(stream): stream
            case let .brotli(stream): stream
            case let .filter(stream): stream
            case let .aes(stream): stream
            case let .bcj2(stream): stream
            }
        }

        /// The input at `index`.
        func input(_ index: Int) -> StreamInput {
            switch self {
            case let .copy(stream): stream.input
            case let .decoder(stream): stream.input
            case let .brotli(stream): stream.input
            case let .filter(stream): stream.input
            case let .aes(stream): stream.input
            case let .bcj2(stream):
                switch index {
                case 0: stream.main
                case 1: stream.calls
                case 2: stream.jumps
                default: stream.rangeCoder
                }
            }
        }
    }

    private enum Kind {
        case copy, decoder, brotli, filter, aes, bcj2
    }

    /// - Parameter readsWhole: This decoder and those beside it decode every folder between them.
    init(archive: ArchiveStorage, readsWhole: Bool = false) {
        self.archive = archive
        self.readsWhole = readsWhole
    }

    /// Frees the coders (their windows and models): after a large folder, or when the decoder will sit idle.
    func releaseMemory() {
        coders.removeAll()
    }

    /// A decoder keeps its coders' memory across folders only while it's this small (``Memory/model``): a larger one is
    /// made again for each folder, so what it held goes back with its share of the decoder budget. Large enough for
    /// 7-Zip's default models (16 MiB PPMd and LZMA2 dictionaries at `-mx5`, an LZMA window being its dictionary plus
    /// ``lzmaRoom``), so archives at the defaults reuse them, and block segments don't fault a new window in each.
    static let keptMemory = (16 << 20) + lzmaRoom

    /// The method's kind of coder object, and the inputs it takes.
    private static func kind(of method: UInt64) -> (Kind, inputs: Int)? {
        switch method {
        case Coder.Method.copy: (.copy, 1)
        case Coder.Method.lzma, Coder.Method.lzma2, Coder.Method.deflate, Coder.Method.deflate64, Coder.Method.bzip2, Coder.Method.ppmd,
             Coder.Method.zstandard, Coder.Method.lz4:
            (.decoder, 1)
        case Coder.Method.brotli: (.brotli, 1)
        case Coder.Method.delta, Coder.Method.x86, Coder.Method.ppc, Coder.Method.ia64, Coder.Method.arm, Coder.Method.armThumb,
             Coder.Method.sparc, Coder.Method.arm64, Coder.Method.riscv, Coder.Method.swap2, Coder.Method.swap4:
            (.filter, 1)
        case Coder.Method.aes: (.aes, 1)
        case Coder.Method.bcj2: (.bcj2, 4)
        default: nil
        }
    }

    /// Checks that every coder of `folder` can be decoded (with the password the archive has): before anything is
    /// written for it.
    static func check(_ folder: Folder, in database: Database, hasPassword: Bool) throws(SevenZipError) {
        for index in folder.coders {
            let coder = database.coders[index]
            guard let (kind, inputs) = Self.kind(of: coder.method) else { throw .unsupportedMethod(coder.method, "") }
            guard inputs == coder.inputCount else { throw .unsupportedFeature("\(Coder.name(of: coder.method) ?? "a coder") with \(coder.inputCount) inputs") }
            // LZMA2's dictionary byte (0–40, then 4 GiB − 1): one past it names no size. Checked here, before the folder
            // workers split a folder into blocks by it.
            if coder.method == Coder.Method.lzma2 {
                guard let dictionary = database.properties[coder.properties].first, dictionary <= 40 else {
                    throw .unsupportedFeature("LZMA2 properties")
                }
            }
            if kind == .aes, !hasPassword { throw .passwordRequired("") }
        }
    }

    /// The dictionary size LZMA2's property byte gives, which ``check(_:in:hasPassword:)`` has found to be at most 40.
    static func lzma2DictionarySize(_ byte: UInt8) -> Int {
        (try? LZMAProperties.lzma2DictionarySize(byte)) ?? 0
    }

    // MARK: Memory

    /// What decoding a folder (or one of its segments) takes, estimated: what ``SevenZipExtractionOptions/decoderMemory``
    /// bounds.
    struct Memory: Hashable {
        /// The coders' windows and models: LZMA's and LZMA2's dictionaries, capped at what they output; PPMd's whole
        /// model (allocated at its full size whatever the data); bzip2's workspace.
        var model = 0
        /// The coders' buffers.
        var buffers = 0

        var total: Int { model &+ buffers }
    }

    /// A coder's buffers, at most: its input's staging (another coder's output) and its own.
    static let coderBuffers = StreamInput.stagingCapacity + (256 << 10)
    /// bzip2's workspace (900k blocks).
    static let bzip2Workspace = 7_800_000
    /// The most an LZMA window keeps past its dictionary (BytesCompression's room for decoding ahead of it).
    static let lzmaRoom = 4 << 20

    /// A Brotli decoder's window: 16 MiB at most, and room to decode ahead of it.
    static let brotliWindow = 32 << 20
    /// An LZ4 frame decoder's block and history.
    static let lz4Workspace = (4 << 20) + (64 << 10)
    /// The windows Zstandard decoders are made for: most levels', the highest's, and `long`'s. A few, so a decoder goes from
    /// folder to folder without its memory being made again.
    static let zstandardWindows = [8 << 20, 128 << 20, 2 << 30]

    /// The window coder `position` of `folder`, a Zstandard one, is given: the least of ``zstandardWindows`` that its first
    /// frame needs. Where the frame can't be read without decoding (behind another coder than 7zAES), the largest. Both what
    /// it's charged and its decoder's limit: a frame that needs more fails.
    static func zstandardWindow(of folder: Folder, coder position: Int, in archive: ArchiveStorage) -> Int {
        let database = archive.database, largest = zstandardWindows[zstandardWindows.count - 1]
        func packStream(_ input: Int) -> Range<Int>? {
            guard database.inputSources[folder.inputSources.lowerBound + input] < 0,
                  let packed = folder.packedInputs.firstIndex(where: { database.packedInputs[$0] == Int32(input) }) else { return nil }
            let stream = folder.firstPackStream + (packed - folder.packedInputs.lowerBound)
            return database.packOffsets[stream]..<database.packOffsets[stream + 1]
        }
        let input = database.coders[folder.coders.lowerBound + position].firstInput
        var scratch: RawStorage?
        var header: FrameHeaders.Zstandard?
        if var range = packStream(input) {
            // Past skippable frames: a few, or it isn't worth knowing.
            for _ in 0..<16 {
                let head = range.lowerBound..<min(range.upperBound, range.lowerBound + FrameHeaders.maximumByteCount)
                header = archive.parts.withBytes(head, scratch: &scratch) { FrameHeaders.zstandard($0) }
                guard case let .skippable(byteCount) = header, byteCount < range.count else { break }
                range = (range.lowerBound + byteCount)..<range.upperBound
            }
        } else {
            let source = Int(database.inputSources[folder.inputSources.lowerBound + input])
            guard source >= 0 else { return largest }
            let coder = database.coders[folder.coders.lowerBound + source]
            guard coder.method == Coder.Method.aes, let password = archive.password, let range = packStream(coder.firstInput), range.count >= 16,
                  let properties = try? AESProperties(database.properties[coder.properties].span.bytes) else { return largest }
            // The first block, decrypted: a frame's header up to its window. The key is derived once for the folders.
            var block = InlineArray<16, UInt8>(repeating: 0)
            var span = block.mutableSpan
            var bytes = MutableRawSpan(mutating: &span)
            archive.parts.withBytes(range.lowerBound..<(range.lowerBound + 16), scratch: &scratch) { bytes.copyBytes(from: $0, toByteOffset: 0) }
            var decryptor = AES.CBCDecryptor(key: archive.keys.key(for: properties, password: password).span.bytes, iv: properties.iv)
            decryptor.decrypt(&bytes)
            decryptor.wipe()
            header = FrameHeaders.zstandard(block.span.bytes)
        }
        guard case let .frame(windowSize) = header else { return largest }
        return zstandardWindows.first { UInt64($0) >= windowSize } ?? largest
    }

    /// The memory decoding `folder` takes, its coders' outputs capped at `output` bytes if given (a segment of one
    /// independent run; otherwise each coder's own unpack size). Run after ``check(_:in:hasPassword:)``.
    static func memory(of folder: Folder, in archive: ArchiveStorage, output: Int? = nil) -> Memory {
        let database = archive.database
        var memory = Memory()
        for position in 0..<folder.coders.count {
            let coder = database.coders[folder.coders.lowerBound + position]
            let properties = database.properties[coder.properties]
            let size = min(database.unpackSizes[folder.unpackSizes.lowerBound + position], output ?? .max)
            memory.buffers &+= coder.method == Coder.Method.bcj2 ? 4 * coderBuffers : coderBuffers
            switch coder.method {
            case Coder.Method.lzma where properties.count >= 5:
                let dictionary = Int(properties[properties.startIndex + 1]) | Int(properties[properties.startIndex + 2]) << 8
                    | Int(properties[properties.startIndex + 3]) << 16 | Int(properties[properties.startIndex + 4]) << 24
                memory.model &+= lzmaWindow(dictionary: dictionary, output: size)
            case Coder.Method.lzma2 where !properties.isEmpty:
                memory.model &+= lzmaWindow(dictionary: lzma2DictionarySize(properties[properties.startIndex]), output: size)
            case Coder.Method.ppmd where properties.count >= 5:
                memory.model &+= Int(properties[properties.startIndex + 1]) | Int(properties[properties.startIndex + 2]) << 8
                    | Int(properties[properties.startIndex + 3]) << 16 | Int(properties[properties.startIndex + 4]) << 24
            case Coder.Method.bzip2:
                memory.model &+= bzip2Workspace
            case Coder.Method.zstandard:
                // The window and as much again to decode ahead of it, no more than the output.
                let window = zstandardWindow(of: folder, coder: position, in: archive)
                memory.model &+= min(window &+ min(window, 16 << 20), size)
            case Coder.Method.brotli:
                memory.model &+= min(brotliWindow, size)
            case Coder.Method.lz4:
                memory.model &+= min(lz4Workspace, size)
            default:
                break
            }
        }
        return memory
    }

    /// An LZMA or LZMA2 window: the dictionary and room to decode ahead of it, no more than the output.
    static func lzmaWindow(dictionary: Int, output: Int) -> Int {
        min(dictionary &+ min(dictionary, lzmaRoom), output)
    }

    /// Wires folder `index`'s coders and returns the stream of its data.
    func start(_ index: Int) throws(SevenZipError) -> any ByteStream {
        let database = archive.database
        let folder = database.folders[index]
        try Self.check(folder, in: database, hasPassword: archive.password != nil)
        let count = folder.coders.count
        // The objects: reused where the method's kind is the same as last time at this position.
        for position in 0..<count {
            let coder = database.coders[folder.coders.lowerBound + position]
            guard let (kind, _) = Self.kind(of: coder.method) else { throw .unsupportedMethod(coder.method, "") }
            if position < coders.count, Self.kind(of: coders[position]) == kind { continue }
            let object: CoderObject = switch kind {
            case .copy: .copy(CopyStream())
            case .decoder: .decoder(DecoderStream(minimumWindowSize: archive.lzmaWindowHint))
            case .brotli: .brotli(BrotliStream())
            case .filter: .filter(FilterStream())
            case .aes: .aes(AESStream())
            case .bcj2: .bcj2(BCJ2Stream())
            }
            if position < coders.count { coders[position] = object } else { coders.append(object) }
        }
        // Each coder's parameters: its method's properties and output size.
        for position in 0..<count {
            let coder = database.coders[folder.coders.lowerBound + position]
            let size = database.unpackSizes[folder.unpackSizes.lowerBound + position]
            let properties = database.properties[coder.properties]
            let window = coder.method == Coder.Method.zstandard ? Self.zstandardWindow(of: folder, coder: position, in: archive) : 0
            try configure(coders[position], method: coder.method, properties: properties, size: size, window: window)
        }
        // Each input's source: another coder's output, or a pack stream.
        for position in 0..<count {
            let coder = database.coders[folder.coders.lowerBound + position]
            for input in 0..<coder.inputCount {
                let folderInput = coder.firstInput + input
                let source = Int(database.inputSources[folder.inputSources.lowerBound + folderInput])
                let target = coders[position].input(input)
                if source >= 0 {
                    target.reset(upstream: coders[source].stream)
                } else {
                    guard let packed = folder.packedInputs.firstIndex(where: { database.packedInputs[$0] == Int32(folderInput) }) else {
                        throw .invalidHeader("folder's packed streams")
                    }
                    let stream = folder.firstPackStream + (packed - folder.packedInputs.lowerBound)
                    target.reset(archive.parts, range: database.packOffsets[stream]..<database.packOffsets[stream + 1], readsWhole: readsWhole)
                }
            }
        }
        return coders[folder.mainCoder].stream
    }

    private static func kind(of object: CoderObject) -> Kind {
        switch object {
        case .copy: .copy
        case .decoder: .decoder
        case .brotli: .brotli
        case .filter: .filter
        case .aes: .aes
        case .bcj2: .bcj2
        }
    }

    /// Sets a coder object up for a folder: its method's properties (read in place: nothing is allocated for a
    /// folder like the last), output size, and for Zstandard the window it may take.
    private func configure(
        _ object: CoderObject, method: UInt64, properties: ArraySlice<UInt8>, size: Int, window: Int
    ) throws(SevenZipError) {
        @inline(__always) func byte(_ index: Int) -> UInt8 { properties[properties.startIndex + index] }
        switch object {
        case let .copy(stream):
            stream.reset(size: size)
        case let .brotli(stream):
            stream.reset(size: size)
        case let .decoder(stream):
            switch method {
            case Coder.Method.lzma:
                let lzma = try rethrowing(as: { _ in SevenZipError.unsupportedFeature("LZMA properties") }) { () throws(BytesError) in
                    try LZMAProperties(sevenZipProperties: properties.span.bytes)
                }
                try stream.reset(format: .lzma(lzma, uncompressedSize: size), size: size)
            case Coder.Method.lzma2:
                guard properties.count >= 1, byte(0) <= 40 else { throw .unsupportedFeature("LZMA2 properties") }
                try stream.reset(format: .lzma2(dictionarySize: Self.lzma2DictionarySize(byte(0)), sizeHint: size), size: size)
            case Coder.Method.deflate:
                try stream.reset(format: .deflate(.raw), size: size)
            case Coder.Method.deflate64:
                try stream.reset(format: .deflate64, size: size)
            case Coder.Method.ppmd:
                // The order (1 byte), then the model's memory (32 bits, little-endian).
                let parameters = try rethrowing(as: { _ in SevenZipError.unsupportedFeature("PPMd properties") }) { () throws(BytesError) in
                    try PPMd7zParameters(properties: properties.span.bytes)
                }
                try stream.reset(format: .ppmd7z(parameters, decodedSize: size), size: size)
            // Their properties say which version wrote them and at what level: nothing the decoder needs.
            case Coder.Method.zstandard:
                try stream.reset(format: .zstd(maximumWindowSize: window, sizeHint: size), size: size)
            case Coder.Method.lz4:
                try stream.reset(format: .lz4Frame, size: size)
            default:
                try stream.reset(format: .bzip2, size: size)
            }
        case let .filter(stream):
            try stream.reset(Self.filter(method: method, properties: properties), size: size)
        case let .aes(stream):
            guard let password = archive.password else { throw .passwordRequired("") }
            // The same properties as the last folder's (one salt and IV for every folder, as 7-Zip writes them): the
            // same key and IV.
            if stream.restart(properties: properties, size: size) { break }
            let parameters = try AESProperties(properties.span.bytes)
            stream.reset(key: archive.keys.key(for: parameters, password: password), iv: parameters.iv, size: size, properties: properties)
        case let .bcj2(stream):
            stream.reset(size: size)
        }
    }

    private static func filter(method: UInt64, properties: ArraySlice<UInt8>) throws(SevenZipError) -> Filter {
        @inline(__always) func byte(_ index: Int) -> UInt8 { properties[properties.startIndex + index] }
        if method == Coder.Method.delta {
            guard properties.count == 1 else { throw .unsupportedFeature("Delta properties") }
            return Filter(kind: .delta(distance: Int(byte(0)) + 1), startOffset: 0)
        }
        var start: UInt32 = 0
        if !properties.isEmpty {
            // The start offset: 32 bits, little-endian, and nothing else.
            guard properties.count == 4 else { throw .unsupportedFeature("\(Coder.name(of: method) ?? "filter") properties") }
            var reader = AlignedBytesReader(properties.span.bytes)
            start = try! reader.read(Byte4.self, .littleEndian) // Can't fail: 4 bytes (checked).
        }
        let kind: Filter.Kind = switch method {
        case Coder.Method.x86: .x86
        case Coder.Method.arm: .arm
        case Coder.Method.armThumb: .armThumb
        case Coder.Method.arm64: .arm64
        case Coder.Method.ppc: .ppc
        case Coder.Method.sparc: .sparc
        case Coder.Method.ia64: .ia64
        case Coder.Method.riscv: .riscv
        case Coder.Method.swap2: .swap2
        default: .swap4
        }
        return Filter(kind: kind, startOffset: start)
    }
}
