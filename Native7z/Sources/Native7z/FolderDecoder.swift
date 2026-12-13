internal import Bytes
internal import BytesCompression
internal import Disk

/// Decodes folders: wires each folder's coder graph from coder objects it keeps (their decoders' windows and buffers
/// made once, reused by every later folder of the same shape) to the mapped archive's pack streams.
///
/// One per decoding task: a writer's, a folder worker's, or a listing's.
final class FolderDecoder {
    private let archive: ArchiveStorage
    /// Coders by their position in the folder.
    private var coders: [CoderObject] = []

    private enum CoderObject {
        case copy(CopyStream)
        case decoder(DecoderStream)
        case filter(FilterStream)
        case aes(AESStream)
        case bcj2(BCJ2Stream)

        var stream: any ByteStream {
            switch self {
            case let .copy(stream): stream
            case let .decoder(stream): stream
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
        case copy, decoder, filter, aes, bcj2
    }

    init(archive: ArchiveStorage) {
        self.archive = archive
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
        case Coder.Method.lzma, Coder.Method.lzma2, Coder.Method.deflate, Coder.Method.deflate64, Coder.Method.bzip2, Coder.Method.ppmd:
            (.decoder, 1)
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

    /// The memory decoding `folder` takes, its coders' outputs capped at `output` bytes if given (a segment of one LZMA2
    /// block run; otherwise each coder's own unpack size). Run after ``check(_:in:hasPassword:)``.
    static func memory(of folder: Folder, in database: Database, output: Int? = nil) -> Memory {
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
            try configure(coders[position], method: coder.method, properties: properties, size: size)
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
                    target.reset(file: archive.file, range: database.packOffsets[stream]..<database.packOffsets[stream + 1])
                }
            }
        }
        return coders[folder.mainCoder].stream
    }

    private static func kind(of object: CoderObject) -> Kind {
        switch object {
        case .copy: .copy
        case .decoder: .decoder
        case .filter: .filter
        case .aes: .aes
        case .bcj2: .bcj2
        }
    }

    /// Sets a coder object up for a folder: its method's properties (read in place: nothing is allocated for a
    /// folder like the last) and output size.
    private func configure(_ object: CoderObject, method: UInt64, properties: ArraySlice<UInt8>, size: Int) throws(SevenZipError) {
        @inline(__always) func byte(_ index: Int) -> UInt8 { properties[properties.startIndex + index] }
        switch object {
        case let .copy(stream):
            stream.reset(size: size)
        case let .decoder(stream):
            switch method {
            case Coder.Method.lzma:
                // The properties byte (lc, lp, pb), then the dictionary's size (32 bits, little-endian).
                let lzma: LZMAProperties
                do throws(BytesError) {
                    var reader = AlignedBytesReader(properties.span.bytes)
                    lzma = try LZMAProperties(byte: reader.read(Byte.self).rawValue, dictionarySize: Int(reader.read(Byte4.self, .littleEndian)))
                } catch {
                    throw .unsupportedFeature("LZMA properties")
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
                let parameters: PPMd7zParameters
                do throws(BytesError) {
                    parameters = try PPMd7zParameters(properties: properties.span.bytes)
                } catch {
                    throw .unsupportedFeature("PPMd properties")
                }
                try stream.reset(format: .ppmd7z(parameters, decodedSize: size), size: size)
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
