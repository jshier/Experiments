import BytesTestSupport

public extension TestCabinet {
    /// `count` files of 1–3 KB of text, 100 to a directory, in one MSZIP folder.
    static func smallFiles(_ count: Int) -> TestCabinet {
        var sizes = SplitMix64(seed: 7)
        let files = (0..<count).map { (name: "folder\($0 / 100)\\file\($0).txt", size: 1024 + Int(sizes.next() % 2048)) }
        return TestCabinet(.msZip(SampleBytes.text(files.reduce(0) { $0 + $1.size }, seed: 1)), files: files)
    }

    /// Eight files of 4 MB of text, a folder each, MSZIP and LZX in turn.
    static func textFolders() -> TestCabinet {
        let folders = (0..<8).map { index in
            let data = SampleBytes.text(4 << 20, seed: UInt64(index))
            return index % 2 == 0 ? Folder.msZip(data) : .lzx(data, windowBits: 21)
        }
        return TestCabinet(folders: folders, files: (0..<8).map { .init("file\($0)", folder: $0, size: 4 << 20) })
    }
}
