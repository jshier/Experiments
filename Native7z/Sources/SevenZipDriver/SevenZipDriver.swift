import Disk
import Foundation
import Native7z

/// Native7z as a program, for timing it against `7zz` (`./compare`): `t ARCHIVE [DECODERS]` tests an archive, `x ARCHIVE DIRECTORY [DECODERS [MIB]]` extracts it into a new directory, with
/// at most MIB of decoded chunks waiting for the writers (DECODERS 0: the machine's own choice).
/// The password, where one is needed, is the test data's.
@main enum SevenZipDriver {
    static func main() async {
        let arguments = CommandLine.arguments.dropFirst()
        guard let command = arguments.first, command == "t" || command == "x", arguments.count >= (command == "t" ? 2 : 3) else {
            print("usage: SevenZipDriver t ARCHIVE [DECODERS] | x ARCHIVE DIRECTORY [DECODERS [MIB]]")
            exit(2)
        }
        let rest = Array(arguments.dropFirst())
        var options = SevenZipExtractionOptions()
        let numbers = rest.dropFirst(command == "t" ? 1 : 2).compactMap { Int($0) }
        if let decoders = numbers.first, decoders > 0 { options.maxDecoders = decoders }
        if numbers.count > 1 { options.decodingMemory = numbers[1] << 20 }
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
