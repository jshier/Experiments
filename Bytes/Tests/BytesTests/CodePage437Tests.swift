import Bytes
import BytesTesting
import Foundation
import Testing

/// Code page 437 against CoreFoundation's `kCFStringEncodingDOSLatinUS`, every byte, through each entry point.
@Suite struct CodePage437Tests {
    @Test(.appleReference("CoreFoundation's DOS Latin US"))
    func everyByteMatchesCoreFoundation() throws {
        #if canImport(Darwin)
        let encoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue))
        )
        for value in 0...255 {
            let byte = UInt8(value)
            let bytes = [byte]
            let expected = try #require(String(bytes: bytes, encoding: encoding))
            #expect(String(CodePage437.scalar(byte)) == expected, "byte \(value)")
            #expect(CodePage437.string(bytes.span) == expected, "byte \(value)")
            var utf8: [UInt8] = [0x41]
            CodePage437.appendUTF8(of: bytes.span, to: &utf8)
            #expect(utf8 == [0x41] + Array(expected.utf8), "byte \(value)")
        }
        #endif
    }

    @Test func mixedText() {
        let bytes: [UInt8] = [0x52, 0x82, 0x73, 0x75, 0x6D, 0x82, 0x20, 0xB0, 0xE0]
        #expect(CodePage437.string(bytes.span) == "Résumé ░α")
        var utf8: [UInt8] = []
        CodePage437.appendUTF8(of: bytes.span, to: &utf8)
        #expect(String(decoding: utf8, as: UTF8.self) == "Résumé ░α")
    }
}
