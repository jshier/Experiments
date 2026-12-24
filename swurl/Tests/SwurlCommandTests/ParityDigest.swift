import CryptoKit
import Foundation

/// The answers to Digest challenges in a request as text: the client's nonce is random, and the proof depends on it. So the proof is computed
/// again here, with CryptoKit, and replaced by whether it's right.
extension Parity {
    /// The passwords the cases use, by user.
    private static let passwords = ["u": "p", "user": "pass", "q\"\\u": "p", "n": "np", "é": "é", "u2": "p2"]

    static func judgingDigests(_ request: String) -> String {
        guard request.contains("Digest username=") else { return request }
        // By scalars: "\r\n" is one character.
        let lines = request.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
        // (A body ends without a line end, so the next request's line may follow it.)
        var method = "", results: [String] = []
        for line in lines {
            if line.contains(" HTTP/1.") { method = String(line.split(separator: " ")[0].reversed().prefix { $0.isUppercase }.reversed()) }
            results.append(line.contains("Digest username=") ? judged(line, method: method) : line)
        }
        return results.joined(separator: "\n")
    }

    private static func judged(_ line: String, method: String) -> String {
        var fields: [String: String] = [:]
        for match in line.matches(of: /([a-z]+)=("((?:[^"\\]|\\.)*)"|[^,\s]+)/) {
            fields[String(match.1)] = match.3.map { String($0).replacing(/\\(.)/) { String($0.1) } } ?? String(match.2)
        }
        guard let nonce = fields["nonce"], let realm = fields["realm"], let uri = fields["uri"], let response = fields["response"] else { return line }
        let algorithm = (fields["algorithm"] ?? "MD5").uppercased()
        func hash(_ text: String) -> String {
            let data = Data(text.utf8)
            let digest: [UInt8] = algorithm.hasPrefix("SHA-256") ? Array(SHA256.hash(data: data)) : Array(Insecure.MD5.hash(data: data))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        var user = fields["username"] ?? ""
        if fields["userhash"] == "true" { user = passwords.keys.first { hash("\($0):\(realm)") == user } ?? user }
        let cnonce = fields["cnonce"] ?? ""
        var key = hash("\(user):\(realm):\(passwords[user] ?? "?")")
        if algorithm.hasSuffix("-SESS") { key = hash("\(key):\(nonce):\(cnonce)") }
        let request = hash("\(method):\(uri)" + (fields["qop"] == "auth-int" ? ":" + hash("") : ""))
        let proof = fields["qop"].map { hash("\(key):\(nonce):\(fields["nc"] ?? ""):\(cnonce):\($0):\(request)") } ?? hash("\(key):\(nonce):\(request)")
        var text = line.replacing(response, with: proof == response ? "{right}" : "{wrong}")
        if !cnonce.isEmpty { text = text.replacing(cnonce, with: "{\(cnonce.count) characters}") }
        return text
    }
}
