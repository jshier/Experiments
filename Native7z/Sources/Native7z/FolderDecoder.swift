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
        case ppmd(PPMdStream)
        case bcj2(BCJ2Stream)

        var stream: any ByteStream {
            switch self {
            case let .copy(stream): stream
            case let .decoder(stream): stream
            case let .filter(stream): stream
            case let .aes(stream): stream
            case let .ppmd(stream): stream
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
            case let .ppmd(stream): stream.input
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
        case copy, decoder, filter, aes, ppmd, bcj2
    }

    init(archive: ArchiveStorage) {
        self.archive = archive
    }

    /// Frees the coders (their windows and models): after a large folder, or when the decoder will sit idle.
    func releaseMemory() {
        coders.removeAll()
    }

    /// The method's kind of coder object, and the inputs it takes.
    private static func kind(of method: UInt64) -> (Kind, inputs: Int)? {
        switch method {
        case Coder.Method.copy: (.copy, 1)
        case Coder.Method.lzma, Coder.Method.lzma2, Coder.Method.deflate, Coder.Method.deflate64, Coder.Method.bzip2: (.decoder, 1)
        case Coder.Method.delta, Coder.Method.x86, Coder.Method.ppc, Coder.Method.ia64, Coder.Method.arm, Coder.Method.armThumb,
             Coder.Method.sparc, Coder.Method.arm64, Coder.Method.riscv, Coder.Method.swap2, Coder.Method.swap4:
            (.filter, 1)
        case Coder.Method.aes: (.aes, 1)
        case Coder.Method.ppmd: (.ppmd, 1)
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
            // LZMA2's dictionary byte (0–40) picks the xz framing it's decoded behind, here and in the folder workers'
            // block segments: one past it has none.
            if coder.method == Coder.Method.lzma2 {
                guard let dictionary = database.properties[coder.properties].first, dictionary <= 40 else {
                    throw .unsupportedFeature("LZMA2 properties")
                }
            }
            if kind == .aes, !hasPassword { throw .passwordRequired("") }
        }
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
            case .decoder: .decoder(DecoderStream())
            case .filter: .filter(FilterStream())
            case .aes: .aes(AESStream())
            case .ppmd: .ppmd(PPMdStream())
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
        case .ppmd: .ppmd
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
                try stream.reset(format: .xz(sizeHint: size), size: size, prefix: archive.xzPrefix(dictionaryByte: byte(0)))
            case Coder.Method.deflate:
                try stream.reset(format: .deflate(.raw), size: size)
            case Coder.Method.deflate64:
                try stream.reset(format: .deflate64, size: size)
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
        case let .ppmd(stream):
            try stream.reset(properties: properties.span.bytes, size: size)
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
