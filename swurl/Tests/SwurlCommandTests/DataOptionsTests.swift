import BytesTestSupport
import Foundation
import SwurlCommand
import Testing

private func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

@Suite struct DataOptionsTests {
    @Test func curlsBody() throws {
        // What curl 8.24.0 sent for `-d @f --data-urlencode n@f --data-urlencode '=x y*~.-_é!'`.
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let path = directory.url.path + "/f"
        try Data("a b\r\nc\0d&=\n".utf8).write(to: URL(filePath: path))
        var body = PostData()
        try body.append(.data, Array("@\(path)".utf8))
        try body.append(.urlEncode, Array("n@\(path)".utf8))
        try body.append(.urlEncode, Array("=x y*~.-_é!".utf8))
        #expect(text(body.bytes) == "a bcd&=&n=a+b%0D%0Ac%00d%26%3D%0A&x+y%2A~.-_%C3%A9%21")
    }

    @Test(arguments: [
        ([(DataOption.data, ""), (.data, "a")], "a"),
        ([(.data, "a"), (.data, ""), (.raw, "@x")], "a&&@x"),
        ([(.json, "{"), (.json, "}")], "{}"),
        ([(.urlEncode, "a b&")], "a+b%26"),
        ([(.urlEncode, "n=a=b@c")], "n=a%3Db%40c"),
        ([(.urlEncode, "=@")], "%40"),
    ]) func joining(options: [(DataOption, String)], expected: String) throws {
        var body = PostData()
        for (option, value) in options { try body.append(option, Array(value.utf8)) }
        #expect(text(body.bytes) == expected)
        #expect(body.isGiven)
    }

    @Test func queries() throws {
        var query = QueryData()
        #expect(query.bytes == nil)
        try query.append([])
        try query.append(Array("+a b".utf8))
        try query.append(Array("n=a b".utf8))
        #expect(text(query.bytes ?? []) == "&a b&n=a+b")
    }

    @Test func missingFile() {
        var body = PostData()
        let error = #expect(throws: DataFileError.self) { try body.append(.binary, Array("@/nonexistent/f".utf8)) }
        #expect(error?.message == "Failed to open /nonexistent/f")
    }
}
