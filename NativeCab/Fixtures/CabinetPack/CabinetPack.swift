import ArgumentParser
import BytesTestSupport
import CabinetTestArchives
import Foundation

/// Writes the large cabinets whole programs are compared on (`Tools/test-data fetch cabinet-large`), with the encoders the tests
/// use: no tool here writes LZX or Quantum, or several folders.
@main
struct CabinetPack: ParsableCommand {
    enum Kind: String, CaseIterable, ExpressibleByArgument {
        case lzx, mszip, quantum
        case small = "small-10000"
        case folders
    }

    static let configuration = CommandConfiguration(
        commandName: "cabinet-pack",
        abstract: "Write a cabinet of FILES in one folder (lzx, mszip, quantum), or of generated text (small-10000, folders)."
    )

    @Argument(help: "lzx, mszip, quantum, small-10000, or folders.") var kind: Kind
    @Argument(help: "The cabinet to write.") var output: String
    @Argument(help: "The files to pack.") var files: [String] = []

    func validate() throws {
        let packsFiles = [Kind.lzx, .mszip, .quantum].contains(kind)
        guard packsFiles != files.isEmpty else { throw ValidationError(packsFiles ? "No files to pack." : "\(kind.rawValue) takes no files.") }
    }

    func run() throws {
        try Data(cabinet().bytes()).write(to: URL(filePath: output))
    }

    func cabinet() throws -> TestCabinet {
        switch kind {
        case .small: return .smallFiles(10000)
        case .folders: return .textFolders()
        case .lzx, .mszip, .quantum:
            var data: [UInt8] = [], entries: [(name: String, size: Int)] = []
            for file in files {
                let url = URL(filePath: file), bytes = try Data(contentsOf: url)
                data += bytes
                entries.append((url.lastPathComponent, bytes.count))
            }
            let folder: TestCabinet.Folder = switch kind {
            case .lzx: .lzx(data, windowBits: 21, translationSize: 12_000_000, blockSize: 1 << 17)
            case .quantum: .quantum(data, windowBits: 21)
            default: .msZip(data)
            }
            return TestCabinet(folder, files: entries)
        }
    }
}
