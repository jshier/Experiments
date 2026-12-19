import Base64Ladder
import Foundation
import Testing

private struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private let steps: [(name: String, decode: @Sendable (String) -> [UInt8]?)] = [
    ("step 0", decodeStep0),
    ("step 1", decodeStep1),
    ("step 2", decodeStep2),
    ("step 3", decodeStep3),
    ("step 4a", { Array($0.utf8).withSpan(decodeStep4a) }),
    ("step 4b", { Array($0.utf8).withSpan(decodeStep4b) }),
    ("step 4c", { Array($0.utf8).withSpan(decodeStep4c) }),
    ("step 4d", { Array($0.utf8).withSpan(decodeStep4d) }),
    ("step 5", { Array($0.utf8).withSpan(decodeStep5) }),
    ("step 6", { Array($0.utf8).withSpan(decodeStep6) }),
    ("step 0, switch", decodeStep0Switch),
    ("step 0, if chain", decodeStep0If),
    ("step 0, big switch", decodeStep0BigSwitch),
    ("step 1, switch", decodeStep1Switch),
    ("step 1, if chain", decodeStep1If),
    ("step 1, big switch", decodeStep1BigSwitch),
    ("step 4a, switch", { Array($0.utf8).withSpan(decodeStep4aSwitch) }),
    ("step 4a, if chain", { Array($0.utf8).withSpan(decodeStep4aIf) }),
    ("step 4a, big switch", { Array($0.utf8).withSpan(decodeStep4aBigSwitch) }),
    ("step 4c, switch", { Array($0.utf8).withSpan(decodeStep4cSwitch) }),
    ("step 4c, if chain", { Array($0.utf8).withSpan(decodeStep4cIf) }),
    ("step 4c, big switch", { Array($0.utf8).withSpan(decodeStep4cBigSwitch) }),
]

private extension [UInt8] {
    func withSpan<R>(_ body: (Span<UInt8>) -> R) -> R { body(span) }
}

// Foundation, made strict: it also accepts misplaced or extra "=" and non-zero unused bits (RFC 4648 section 3.5), so a
// result counts only if it encodes back to the same text.
private func reference(_ text: String) -> [UInt8]? {
    guard let data = Data(base64Encoded: text), data.base64EncodedString() == text else { return nil }
    return Array(data)
}

private func check(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
    let expected = reference(text)
    for step in steps {
        #expect(step.decode(text) == expected, "\(step.name) on \(text.prefix(40)) (\(text.utf8.count) characters)",
                sourceLocation: sourceLocation)
    }
}

@Suite struct Base64LadderTests {
    @Test func validInputs() {
        var random = SplitMix64(state: 1)
        for length in Array(0...70) + [255, 256, 257, 1000, 1023, 4096, 10001] {
            let bytes = (0..<length).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let text = Data(bytes).base64EncodedString()
            check(text)
            #expect(reference(text) == bytes)
        }
    }

    @Test func invalidCharacters() {
        var random = SplitMix64(state: 2)
        let bad: [Character] = ["!", " ", "\n", "-", "_", "@", "[", "`", "{", "\u{7F}", "\u{E9}", "="]
        for length in [1, 2, 3, 4, 5, 8, 9, 12, 31, 48, 64, 65, 100, 255, 1000] {
            let bytes = (0..<length).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            let characters = Array(Data(bytes).base64EncodedString())
            for position in Set([0, 1, characters.count / 2, characters.count - 2, characters.count - 1]) where position >= 0 {
                for character in bad {
                    var copy = characters
                    copy[position] = character
                    check(String(copy))
                }
            }
        }
    }

    @Test func kelvinSignIsAKToCharacters() {
        // U+212A KELVIN SIGN is canonically equivalent to "K", so the Character-based step 0 (a dictionary keyed by
        // Character) and the 64-case Character switch (equality) accept it as "K". Every byte-based step, the
        // Character range switches (they take the value from `asciiValue`), and Foundation reject it. Step 0 is left
        // as people write it.
        let text = "AAA\u{212A}"
        #expect(reference(text) == nil)
        let acceptingK: Set = ["step 0", "step 0, big switch"]
        for step in steps {
            #expect(step.decode(text) == (acceptingK.contains(step.name) ? [0, 0, 10] : nil), "\(step.name)")
        }
    }

    @Test func wrongLengthsAndPadding() {
        for text in ["A", "AB", "ABC", "ABCDE", "AA=", "AA=A", "A===", "====", "=AAA", "AAAA=", "AAAA==", "AAAA===",
                     "AB==AAAA", "AAA=AAAA", "QQ==", "QUI=", "QUJD", "", "AAAA====", "A=A=", "AA==A===",
                     "Qi==", "ZCm=", "QUJDRA==", "QUJDREU=", "\u{1F600}AAA", "AA\u{1F600}", "AAAB\u{301}"] {
            check(text)
        }
    }
}
