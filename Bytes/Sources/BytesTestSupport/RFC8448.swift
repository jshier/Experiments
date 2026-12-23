import Foundation

/// RFC 8448's example handshakes (the repository's TestData/rfc8448, made by `Tools/test-data fetch rfc8448`): its values
/// by heading and field.
public struct RFC8448 {
    let lines: [Substring]

    /// The document's text, or one section of it.
    ///
    /// - Parameter section: The section, such as 3 for the simple 1-RTT handshake; nil for all of it.
    /// - Throws: ``TestData/Missing`` if it hasn't been fetched.
    public init(section: Int? = nil) throws {
        let text = try String(contentsOf: TestData.file(set: "rfc8448", name: "rfc8448.txt"), encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let section else {
            self.lines = lines
            return
        }
        // Headings start in the first column (the contents' entries are indented).
        let start = lines.firstIndex { $0.hasPrefix("\(section).  ") }!
        self.lines = Array(lines[start..<lines.firstIndex { $0.hasPrefix("\(section + 1).  ") }!])
    }

    /// The bytes of `field` (as in `secret (32 octets):`) after the `occurrence`th line containing `heading`. Hex
    /// continues on the next lines; page breaks in between are skipped.
    ///
    /// - Parameters:
    ///   - heading: Text in the step's heading.
    ///   - field: The value's name.
    ///   - occurrence: Which of the headings, from 1.
    /// - Returns: The bytes, as many as the field says.
    public func value(_ heading: String, _ field: String, occurrence: Int = 1) -> [UInt8] {
        var index = 0
        var found = 0
        while index < lines.count {
            if lines[index].contains(heading) {
                found += 1
                if found == occurrence { break }
            }
            index += 1
        }
        precondition(index < lines.count, "No \(heading) #\(occurrence)")
        while !lines[index].drop(while: { $0 == " " }).hasPrefix(field + " (") {
            index += 1
        }
        let line = lines[index]
        let open = line.firstIndex(of: "(")!, close = line.firstIndex(of: ")")!
        let count = Int(line[line.index(after: open)..<close].split(separator: " ")[0])!
        var bytes: [UInt8] = []
        var rest = line[line.index(line.firstIndex(of: ":")!, offsetBy: 1)...]
        while bytes.count < count {
            let tokens = rest.split(separator: " ")
            if !tokens.isEmpty, tokens.allSatisfy({ $0.count == 2 && UInt8($0, radix: 16) != nil }) {
                bytes += tokens.map { UInt8($0, radix: 16)! }
            }
            index += 1
            rest = lines[index]
        }
        precondition(bytes.count == count, "\(heading) \(field): \(bytes.count) of \(count) bytes")
        return bytes
    }
}
