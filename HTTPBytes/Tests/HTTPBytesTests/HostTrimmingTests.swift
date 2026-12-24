import Bytes
import HTTPBytes
import Testing

struct HostTrimmingTests {
    @Test(arguments: [("[::1]", "::1"), ("[]", ""), ("[", "["), ("]", "]"), ("", ""), ("[a", "[a"), ("a]", "a]"), ("[[a]]", "[a]"), ("[a].", "[a].")])
    func brackets(host: String, expected: String) {
        #expect([UInt8](copying: HTTPHost.withoutBrackets(Array(host.utf8).span.bytes)) == Array(expected.utf8))
    }

    @Test(arguments: [("a.", "a"), (".", ""), ("", ""), ("a..", "a."), (".a", ".a"), ("[a].", "[a]")])
    func trailingDot(host: String, expected: String) {
        #expect([UInt8](copying: HTTPHost.withoutTrailingDot(Array(host.utf8).span.bytes)) == Array(expected.utf8))
    }
}
