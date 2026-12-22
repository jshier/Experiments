import Bytes
import BytesCompression
import BytesTestSupport
import CabinetTestArchives

/// What the cabinet codecs' tests share: data with matches at every distance, and folders decoded a block at a time.
enum CabinetSamples {
    /// `count` bytes of random runs, text, and copies from up to `reach` back; x86 calls among them with `calls`.
    static func data(_ count: Int, reach: Int = 1 << 21, calls: Bool = false, seed: UInt64 = 1) -> [UInt8] {
        var random = SplitMix64(seed: seed)
        func below(_ limit: Int) -> Int { Int(random.next() % UInt64(limit)) }
        var data: [UInt8] = []
        data.reserveCapacity(count + 400)
        while data.count < count {
            switch below(5) {
            case 0:
                for _ in 0..<below(60) {
                    data.append(UInt8(below(256)))
                }
            case 1:
                for _ in 0..<below(200) {
                    data.append(UInt8(97 + min(below(26), below(26))))
                }
            case 2 where calls:
                let target = [below(200_000), -below(200_000), below(1 << 31), -below(1 << 31)][below(4)]
                data.append(0xE8)
                for byte in 0..<4 {
                    data.append(UInt8(truncatingIfNeeded: target >> (8 * byte)))
                }
            default:
                guard data.count > 10 else { continue }
                let distance = 1 + below(below(2) == 0 ? min(data.count, reach) : min(data.count, 90))
                for _ in 0..<(2 + below(below(3) == 0 ? 300 : 12)) {
                    data.append(data[data.count - distance])
                }
            }
        }
        return Array(data[..<count])
    }

    /// Everything `folder` decodes to, block by block into outputs of `outputBlocks` blocks each.
    static func decode(_ folder: TestCabinet.Folder, with decoder: inout CabinetDecoder, outputBlocks: Int = 1000) throws(BytesError) -> [UInt8] {
        try decoder.reset(CabinetMethod(typeCompress: UInt16(folder.type)))
        var result: [UInt8] = []
        var next = 0
        while next < folder.blocks.count {
            let blocks = folder.blocks[next..<min(next + outputBlocks, folder.blocks.count)]
            next = blocks.endIndex
            let size = blocks.reduce(0) { $0 + $1.count }
            // Exactly the room, and bytes past it that must stay as they are.
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size + 64, alignment: 16)
            defer { buffer.deallocate() }
            buffer[size...].initializeMemory(as: UInt8.self, repeating: 0xC5)
            let room = UnsafeMutableRawBufferPointer(rebasing: buffer[..<size])
            var output = OutputRawSpan(buffer: room, initializedCount: 0)
            for block in blocks {
                let before = output.byteCount
                try decoder.decompress(block.packed.span.bytes, byteCount: block.count, into: &output)
                precondition(output.byteCount == before + block.count)
            }
            let count = output.finalize(for: room)
            precondition(count == size && buffer[size...].allSatisfy { $0 == 0xC5 })
            result += buffer[..<size]
        }
        return result
    }

    static func decode(_ folder: TestCabinet.Folder) throws(BytesError) -> [UInt8] {
        var decoder = CabinetDecoder()
        return try decode(folder, with: &decoder)
    }
}
