import Foundation

// Versions 0 and 1 of the headers example, cut off after each stage, so that the mallocs each stage adds can be
// counted (each row's count minus the row before it) and set against the head's lines, names, and values. Every
// stage returns something derived from its work, so that none is optimized away.

/// Version 0 through stage `stage`: 1 decodes the String; 2 splits it into lines; 3 splits each header line at the
/// colon; 4 trims the value; 5 trims the name; 6 lowercases the name; 7 fills the dictionary (all of version 0).
@inline(never)
func headersStep0Stages(_ head: [UInt8], through stage: Int) -> Int {
    let text = String(decoding: head, as: UTF8.self)
    guard stage >= 2 else { return text.utf8.count }
    let lines = text.components(separatedBy: "\r\n")
    guard stage >= 3 else { return lines.count }
    var headers: [String: String] = [:]
    var total = 0
    for line in lines.dropFirst() where !line.isEmpty {
        let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { continue }
        guard stage >= 4 else { total &+= parts[1].utf8.count; continue }
        let value = parts[1].trimmingCharacters(in: .whitespaces)
        guard stage >= 5 else { total &+= value.utf8.count; continue }
        let name = parts[0].trimmingCharacters(in: .whitespaces)
        guard stage >= 6 else { total &+= name.utf8.count &+ value.utf8.count; continue }
        let key = name.lowercased()
        guard stage >= 7 else { total &+= key.utf8.count &+ value.utf8.count; continue }
        headers[key] = value
    }
    return total &+ headers.count
}

/// Version 1 through stage `stage`: 1 decodes the String; 2 splits it into lines; 3 finds each colon and the value's
/// start; 4 lowercases the name; 5 fills the dictionary (all of version 1).
@inline(never)
func headersStep1Stages(_ head: [UInt8], through stage: Int) -> Int {
    let text = String(decoding: head, as: UTF8.self)
    guard stage >= 2 else { return text.utf8.count }
    let lines = text.split(separator: "\r\n")
    guard stage >= 3 else { return lines.count }
    var headers: [String: Substring] = [:]
    var total = 0
    for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        let value = line[line.index(after: colon)...].drop(while: { $0 == " " || $0 == "\t" })
        guard stage >= 4 else { total &+= value.utf8.count; continue }
        let key = line[..<colon].lowercased()
        guard stage >= 5 else { total &+= key.utf8.count &+ value.utf8.count; continue }
        headers[key] = value
    }
    return total &+ headers.count
}
