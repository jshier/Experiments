import Disk
import Foundation
import Native7z

/// Native7z as a program, for timing it against `7zz` (`./compare`): `t ARCHIVE [DECODERS]` tests an archive, `x ARCHIVE DIRECTORY [DECODERS]` extracts it into a new directory.
/// The password, where one is needed, is the test data's.
@main enum SevenZipDriver {
    static func main() async {
        let arguments = CommandLine.arguments.dropFirst()
        guard let command = arguments.first, command == "t" || command == "x", arguments.count >= (command == "t" ? 2 : 3) else {
            print("usage: SevenZipDriver t ARCHIVE [DECODERS] | x ARCHIVE DIRECTORY [DECODERS]")
            exit(2)
        }
        let rest = Array(arguments.dropFirst())
        var options = SevenZipExtractionOptions()
        options.maxDecoders = rest.last.flatMap { Int($0) }
        do {
            let archive = try SevenZipArchive(path: FilePath(rest[0]), password: "secret")
            let failures = if command == "t" { try await archive.verify(options: options) } else { try await archive.extract(to: FilePath(rest[1]), options: options).failures }
            for failure in failures { print(failure) }
            exit(failures.isEmpty ? 0 : 1)
        } catch {
            print(error)
            exit(1)
        }
    }
}
