import Bytes
import BytesCrypto
import BytesTestSupport
import CryptoKit
import Foundation
import Testing

// ECDSA signing: RFC 6979's deterministic examples (A.2.5 and A.2.6: every hash, both messages, both curves), the same
// signatures from a given nonce, CryptoKit verifying ours (its own signatures are randomized, so they can't be compared),
// and the hedged form (random additional data) differing per call while verifying.

/// One of RFC 6979's examples: the hash, the message, and the expected nonce and signature (hex).
struct DeterministicExample: Sendable, CustomTestStringConvertible {
    let hash: String
    let message: String
    let k: String
    let r: String
    let s: String

    var testDescription: String { "\(hash), \"\(message)\"" }
}

/// The digest of `message` under the hash RFC 6979 names, and a signing that passes that hash's type.
func exampleDigest(_ hash: String, _ message: String) -> [UInt8] {
    let bytes = Array(message.utf8).span.bytes
    return switch hash {
    case "SHA-1": BytesCrypto.SHA1.hash(bytes).array
    case "SHA-224": BytesCrypto.SHA224.hash(bytes).array
    case "SHA-256": BytesCrypto.SHA256.hash(bytes).array
    case "SHA-384": hashed(BytesCrypto.SHA384.self, Array(message.utf8), splits: [])
    default: hashed(BytesCrypto.SHA512.self, Array(message.utf8), splits: [])
    }
}

@Suite struct ECDSASigningTests {
    static let p256Key = "C9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721"
    static let p256Examples: [DeterministicExample] = [
        .init(hash: "SHA-1", message: "sample",
              k: "882905F1227FD620FBF2ABF21244F0BA83D0DC3A9103DBBEE43A1FB858109DB4",
              r: "61340C88C3AAEBEB4F6D667F672CA9759A6CCAA9FA8811313039EE4A35471D32",
              s: "6D7F147DAC089441BB2E2FE8F7A3FA264B9C475098FDCF6E00D7C996E1B8B7EB"),
        .init(hash: "SHA-224", message: "sample",
              k: "103F90EE9DC52E5E7FB5132B7033C63066D194321491862059967C715985D473",
              r: "53B2FFF5D1752B2C689DF257C04C40A587FABABB3F6FC2702F1343AF7CA9AA3F",
              s: "B9AFB64FDC03DC1A131C7D2386D11E349F070AA432A4ACC918BEA988BF75C74C"),
        .init(hash: "SHA-256", message: "sample",
              k: "A6E3C57DD01ABE90086538398355DD4C3B17AA873382B0F24D6129493D8AAD60",
              r: "EFD48B2AACB6A8FD1140DD9CD45E81D69D2C877B56AAF991C34D0EA84EAF3716",
              s: "F7CB1C942D657C41D436C7A1B6E29F65F3E900DBB9AFF4064DC4AB2F843ACDA8"),
        .init(hash: "SHA-384", message: "sample",
              k: "09F634B188CEFD98E7EC88B1AA9852D734D0BC272F7D2A47DECC6EBEB375AAD4",
              r: "0EAFEA039B20E9B42309FB1D89E213057CBF973DC0CFC8F129EDDDC800EF7719",
              s: "4861F0491E6998B9455193E34E7B0D284DDD7149A74B95B9261F13ABDE940954"),
        .init(hash: "SHA-512", message: "sample",
              k: "5FA81C63109BADB88C1F367B47DA606DA28CAD69AA22C4FE6AD7DF73A7173AA5",
              r: "8496A60B5E9B47C825488827E0495B0E3FA109EC4568FD3F8D1097678EB97F00",
              s: "2362AB1ADBE2B8ADF9CB9EDAB740EA6049C028114F2460F96554F61FAE3302FE"),
        .init(hash: "SHA-1", message: "test",
              k: "8C9520267C55D6B980DF741E56B4ADEE114D84FBFA2E62137954164028632A2E",
              r: "0CBCC86FD6ABD1D99E703E1EC50069EE5C0B4BA4B9AC60E409E8EC5910D81A89",
              s: "01B9D7B73DFAA60D5651EC4591A0136F87653E0FD780C3B1BC872FFDEAE479B1"),
        .init(hash: "SHA-224", message: "test",
              k: "669F4426F2688B8BE0DB3A6BD1989BDAEFFF84B649EEB84F3DD26080F667FAA7",
              r: "C37EDB6F0AE79D47C3C27E962FA269BB4F441770357E114EE511F662EC34A692",
              s: "C820053A05791E521FCAAD6042D40AEA1D6B1A540138558F47D0719800E18F2D"),
        .init(hash: "SHA-256", message: "test",
              k: "D16B6AE827F17175E040871A1C7EC3500192C4C92677336EC2537ACAEE0008E0",
              r: "F1ABB023518351CD71D881567B1EA663ED3EFCF6C5132B354F28D3B0B7D38367",
              s: "019F4113742A2B14BD25926B49C649155F267E60D3814B4C0CC84250E46F0083"),
        .init(hash: "SHA-384", message: "test",
              k: "16AEFFA357260B04B1DD199693960740066C1A8F3E8EDD79070AA914D361B3B8",
              r: "83910E8B48BB0C74244EBDF7F07A1C5413D61472BD941EF3920E623FBCCEBEB6",
              s: "8DDBEC54CF8CD5874883841D712142A56A8D0F218F5003CB0296B6B509619F2C"),
        .init(hash: "SHA-512", message: "test",
              k: "6915D11632ACA3C40D5D51C08DAF9C555933819548784480E93499000D9F0B7F",
              r: "461D93F31B6540894788FD206C07CFA0CC35F46FA3C91816FFF1040AD1581A04",
              s: "39AF9F15DE0DB8D97E72719C74820D304CE5226E32DEDAE67519E840D1194E55"),
    ]

    static let p384Key = "6B9D3DAD2E1B8C1C05B19875B6659F4DE23C3B667BF297BA9AA47740787137D896D5724E4C70A825F872C9EA60D2EDF5"
    static let p384Examples: [DeterministicExample] = [
        .init(hash: "SHA-1", message: "sample",
              k: "4471EF7518BB2C7C20F62EAE1C387AD0C5E8E470995DB4ACF694466E6AB096630F29E5938D25106C3C340045A2DB01A7",
              r: "EC748D839243D6FBEF4FC5C4859A7DFFD7F3ABDDF72014540C16D73309834FA37B9BA002899F6FDA3A4A9386790D4EB2",
              s: "A3BCFA947BEEF4732BF247AC17F71676CB31A847B9FF0CBC9C9ED4C1A5B3FACF26F49CA031D4857570CCB5CA4424A443"),
        .init(hash: "SHA-224", message: "sample",
              k: "A4E4D2F0E729EB786B31FC20AD5D849E304450E0AE8E3E341134A5C1AFA03CAB8083EE4E3C45B06A5899EA56C51B5879",
              r: "42356E76B55A6D9B4631C865445DBE54E056D3B3431766D0509244793C3F9366450F76EE3DE43F5A125333A6BE060122",
              s: "9DA0C81787064021E78DF658F2FBB0B042BF304665DB721F077A4298B095E4834C082C03D83028EFBF93A3C23940CA8D"),
        .init(hash: "SHA-256", message: "sample",
              k: "180AE9F9AEC5438A44BC159A1FCB277C7BE54FA20E7CF404B490650A8ACC414E375572342863C899F9F2EDF9747A9B60",
              r: "21B13D1E013C7FA1392D03C5F99AF8B30C570C6F98D4EA8E354B63A21D3DAA33BDE1E888E63355D92FA2B3C36D8FB2CD",
              s: "F3AA443FB107745BF4BD77CB3891674632068A10CA67E3D45DB2266FA7D1FEEBEFDC63ECCD1AC42EC0CB8668A4FA0AB0"),
        .init(hash: "SHA-384", message: "sample",
              k: "94ED910D1A099DAD3254E9242AE85ABDE4BA15168EAF0CA87A555FD56D10FBCA2907E3E83BA95368623B8C4686915CF9",
              r: "94EDBB92A5ECB8AAD4736E56C691916B3F88140666CE9FA73D64C4EA95AD133C81A648152E44ACF96E36DD1E80FABE46",
              s: "99EF4AEB15F178CEA1FE40DB2603138F130E740A19624526203B6351D0A3A94FA329C145786E679E7B82C71A38628AC8"),
        .init(hash: "SHA-512", message: "sample",
              k: "92FC3C7183A883E24216D1141F1A8976C5B0DD797DFA597E3D7B32198BD35331A4E966532593A52980D0E3AAA5E10EC3",
              r: "ED0959D5880AB2D869AE7F6C2915C6D60F96507F9CB3E047C0046861DA4A799CFE30F35CC900056D7C99CD7882433709",
              s: "512C8CCEEE3890A84058CE1E22DBC2198F42323CE8ACA9135329F03C068E5112DC7CC3EF3446DEFCEB01A45C2667FDD5"),
        .init(hash: "SHA-1", message: "test",
              k: "66CC2C8F4D303FC962E5FF6A27BD79F84EC812DDAE58CF5243B64A4AD8094D47EC3727F3A3C186C15054492E30698497",
              r: "4BC35D3A50EF4E30576F58CD96CE6BF638025EE624004A1F7789A8B8E43D0678ACD9D29876DAF46638645F7F404B11C7",
              s: "D5A6326C494ED3FF614703878961C0FDE7B2C278F9A65FD8C4B7186201A2991695BA1C84541327E966FA7B50F7382282"),
        .init(hash: "SHA-224", message: "test",
              k: "18FA39DB95AA5F561F30FA3591DC59C0FA3653A80DAFFA0B48D1A4C6DFCBFF6E3D33BE4DC5EB8886A8ECD093F2935726",
              r: "E8C9D0B6EA72A0E7837FEA1D14A1A9557F29FAA45D3E7EE888FC5BF954B5E62464A9A817C47FF78B8C11066B24080E72",
              s: "07041D4A7A0379AC7232FF72E6F77B6DDB8F09B16CCE0EC3286B2BD43FA8C6141C53EA5ABEF0D8231077A04540A96B66"),
        .init(hash: "SHA-256", message: "test",
              k: "0CFAC37587532347DC3389FDC98286BBA8C73807285B184C83E62E26C401C0FAA48DD070BA79921A3457ABFF2D630AD7",
              r: "6D6DEFAC9AB64DABAFE36C6BF510352A4CC27001263638E5B16D9BB51D451559F918EEDAF2293BE5B475CC8F0188636B",
              s: "2D46F3BECBCC523D5F1A1256BF0C9B024D879BA9E838144C8BA6BAEB4B53B47D51AB373F9845C0514EEFB14024787265"),
        .init(hash: "SHA-384", message: "test",
              k: "015EE46A5BF88773ED9123A5AB0807962D193719503C527B031B4C2D225092ADA71F4A459BC0DA98ADB95837DB8312EA",
              r: "8203B63D3C853E8D77227FB377BCF7B7B772E97892A80F36AB775D509D7A5FEB0542A7F0812998DA8F1DD3CA3CF023DB",
              s: "DDD0760448D42D8A43AF45AF836FCE4DE8BE06B485E9B61B827C2F13173923E06A739F040649A667BF3B828246BAA5A5"),
        .init(hash: "SHA-512", message: "test",
              k: "3780C4F67CB15518B6ACAE34C9F83568D2E12E47DEAB6C50A4E4EE5319D1E8CE0E2CC8A136036DC4B9C00E6888F66B6C",
              r: "A0D5D090C9980FAF3C2CE57B7AE951D31977DD11C775D314AF55F76C676447D06FB6495CD21B4B6E340FC236584FB277",
              s: "976984E59B4C77B0E8E4460DCA3D9F20E07B9BB1F63BEEFAF576F6B2E8B224634A2092CD3792E0159AD9CEE37659C736"),
    ]

    /// RFC 6979's deterministic signature: the nonce from HMAC_DRBG over the example's hash.
    func deterministic256(_ example: DeterministicExample) throws -> [UInt8] {
        let key = try P256.PrivateKey(rawRepresentation: hex(Self.p256Key).span.bytes)
        let digest = exampleDigest(example.hash, example.message)
        let signature = switch example.hash {
        case "SHA-1": key.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA1.self)
        case "SHA-224": key.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA224.self)
        case "SHA-256": key.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA256.self)
        case "SHA-384": key.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA384.self)
        default: key.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA512.self)
        }
        let valid = key.publicKey.isValidSignature(signature, digest: digest.span.bytes)
        #expect(valid)
        return signature.rawRepresentation
    }

    func deterministic384(_ example: DeterministicExample) throws -> [UInt8] {
        let key = try P384.PrivateKey(rawRepresentation: hex(Self.p384Key).span.bytes)
        let digest = exampleDigest(example.hash, example.message)
        let signature = switch example.hash {
        case "SHA-1": key.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA1.self)
        case "SHA-224": key.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA224.self)
        case "SHA-256": key.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA256.self)
        case "SHA-384": key.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA384.self)
        default: key.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA512.self)
        }
        let valid = key.publicKey.isValidSignature(signature, digest: digest.span.bytes)
        #expect(valid)
        return signature.rawRepresentation
    }

    @Test(arguments: p256Examples)
    func rfc6979P256(_ example: DeterministicExample) throws {
        #expect(try deterministic256(example) == hex(example.r + example.s))
        // The given nonce makes the same signature (the nonce hook the timing driver uses).
        let key = try P256.PrivateKey(rawRepresentation: hex(Self.p256Key).span.bytes)
        let digest = exampleDigest(example.hash, example.message)
        let fixed = try key.signature(digest: digest.span.bytes, nonce: hex(example.k).span.bytes)
        #expect(fixed.rawRepresentation == hex(example.r + example.s))
    }

    @Test(arguments: p384Examples)
    func rfc6979P384(_ example: DeterministicExample) throws {
        #expect(try deterministic384(example) == hex(example.r + example.s))
        let key = try P384.PrivateKey(rawRepresentation: hex(Self.p384Key).span.bytes)
        let digest = exampleDigest(example.hash, example.message)
        let fixed = try key.signature(digest: digest.span.bytes, nonce: hex(example.k).span.bytes)
        #expect(fixed.rawRepresentation == hex(example.r + example.s))
    }

    @Test func rfc6979PublicKeys() throws {
        let key = try P256.PrivateKey(rawRepresentation: hex(Self.p256Key).span.bytes)
        #expect(key.publicKey.x963Representation == hex(
            "04" + "60FED4BA255A9D31C961EB74C6356D68C049B8923B61FA6CE669622E60F29FB6"
                + "7903FE1008B8BC99A41AE9E95628BC64F2F1B20C2D7E9F5177A3C294D4462299"
        ))
        let key384 = try P384.PrivateKey(rawRepresentation: hex(Self.p384Key).span.bytes)
        #expect(key384.publicKey.x963Representation == hex(
            "04" + "EC3A4E415B4E19A4568618029F427FA5DA9A8BC4AE92E02E06AAE5286B300C64DEF8F0EA9055866064A254515480BC13"
                + "8015D9B72D7D57244EA8EF9AC0C621896708A59367F9DFB9F54CA84B3F1C9DB1288B231C3AE0D4FE7344FD2533264720"
        ))
    }

    /// RFC 6979's retry path (step h.3: K = HMAC_K(V ‖ 0x00), V = HMAC_K(V) before each later candidate), against
    /// HMAC_DRBG written out from the RFC: the first nonce is A.2.5's k for SHA-256 and "sample", and the next two match.
    @Test func laterNoncesFollowTheRFC() throws {
        let x = hex(Self.p256Key)
        let h1 = BytesCrypto.SHA256.hash(Array("sample".utf8).span.bytes).array // Below n: its bits2octets is itself.
        func mac(_ key: [UInt8], _ parts: [UInt8]...) -> [UInt8] {
            var mac = BytesCrypto.HMAC<BytesCrypto.SHA256>(key: key.span.bytes)
            for part in parts {
                mac.update(part.span.bytes)
            }
            return mac.finalize()
        }
        var v = [UInt8](repeating: 1, count: 32), k = [UInt8](repeating: 0, count: 32)
        k = mac(k, v, [0], x, h1)
        v = mac(k, v)
        k = mac(k, v, [1], x, h1)
        v = mac(k, v)
        var expected: [[UInt8]] = []
        for index in 0..<3 {
            if index > 0 {
                k = mac(k, v, [0])
                v = mac(k, v)
            }
            v = mac(k, v) // T: one block of SHA-256 is n's 256 bits (each below n: it's 1 − 2⁻³² likely).
            expected.append(v)
        }
        let key = try P256.PrivateKey(rawRepresentation: x.span.bytes)
        let nonces = key.deterministicNonces(digest: h1.span.bytes, hashedWith: BytesCrypto.SHA256.self, count: 3)
        #expect(nonces[0] == hex("A6E3C57DD01ABE90086538398355DD4C3B17AA873382B0F24D6129493D8AAD60"))
        #expect(nonces == expected)
    }

    /// Key derivation, ECDH, and signing set PSTATE.DIT while they run and leave it as they found it.
    @Test func dataIndependentTimingIsRestored() {
        let before = DataIndependentTiming.isSet
        let key = P256.PrivateKey(), key384 = P384.PrivateKey()
        let message = [UInt8](repeating: 7, count: 100)
        _ = key.signature(for: message.span.bytes)
        _ = key.sharedSecret(with: key.publicKey)
        _ = key384.signature(for: message.span.bytes)
        _ = key384.sharedSecret(with: key384.publicKey)
        #expect(DataIndependentTiming.isSet == before)
    }

    /// Where the CPU has DIT, a scope sets it, a nested scope keeps it set after its own restore, and the outer
    /// restore clears it again.
    @Test(.enabled(if: DataIndependentTiming.isAvailable, "the CPU has no FEAT_DIT, or the build no HardwareCrypto"))
    func dataIndependentTimingIsSetAndNests() {
        // Clear to start with, so the restore below shows a clear, not a state that was already set.
        #expect(!DataIndependentTiming.isSet)
        let states = DataIndependentTiming.statesInScopes()
        #expect(states.outer)
        #expect(states.inner)
        #expect(states.afterInner)
        #expect(!DataIndependentTiming.isSet)
        // And during a real operation: signing reads its nonce with DIT set.
        let key = P256.PrivateKey()
        let digest = [UInt8](repeating: 0x5A, count: 32)
        let setWhileSigning = key.ditIsSetWhileSigning(digest: digest.span.bytes)
        #expect(setWhileSigning)
        #expect(!DataIndependentTiming.isSet)
    }

    /// Nonces out of range are refused: 0, n, and anything above.
    @Test func nonceRange() throws {
        let key = try P256.PrivateKey(rawRepresentation: hex(Self.p256Key).span.bytes)
        let digest = BytesCrypto.SHA256.hash(Array("sample".utf8).span.bytes).array
        let order = hex("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551")
        for nonce in [[UInt8](repeating: 0, count: 32), order, [UInt8](repeating: 0xFF, count: 32), [UInt8](repeating: 1, count: 31)] {
            #expect(throws: BytesError.invalidValue) { _ = try key.signature(digest: digest.span.bytes, nonce: nonce.span.bytes) }
        }
        var below = order
        below[31] -= 1
        let edge = try key.signature(digest: digest.span.bytes, nonce: below.span.bytes)
        let edgeValid = key.publicKey.isValidSignature(edge, digest: digest.span.bytes)
        #expect(edgeValid)
        var one = [UInt8](repeating: 0, count: 32)
        one[31] = 1
        let smallest = try key.signature(digest: digest.span.bytes, nonce: one.span.bytes)
        let smallestValid = key.publicKey.isValidSignature(smallest, digest: digest.span.bytes)
        #expect(smallestValid)
    }

    /// Our signatures verify in CryptoKit and in ours, over messages of many lengths; the hedged form differs per call;
    /// the same additional data repeats the signature, other data changes it.
    @Test(arguments: 0..<4)
    func cryptoKitVerifies(round: Int) throws {
        var rng = SplitMix64(seed: UInt64(round) &+ 6979)
        let message = rng.bytes(round &* 97)
        let key = P256.PrivateKey()
        let signature = key.signature(for: message.span.bytes)
        let theirKey = try CryptoKit.P256.Signing.PublicKey(x963Representation: key.publicKey.x963Representation)
        let theirs = try CryptoKit.P256.Signing.ECDSASignature(rawRepresentation: signature.rawRepresentation)
        #expect(theirKey.isValidSignature(theirs, for: Data(message)))
        let ours = key.publicKey.isValidSignature(signature, for: message.span.bytes)
        #expect(ours)
        let again = key.signature(for: message.span.bytes)
        #expect(again != signature, "hedged signatures differ")

        let extra = rng.bytes(32)
        let first = key.signature(for: message.span.bytes, additionalData: extra.span.bytes)
        let repeated = key.signature(for: message.span.bytes, additionalData: extra.span.bytes)
        let plain = key.signature(for: message.span.bytes, additionalData: RawSpan())
        #expect(repeated == first)
        #expect(plain != first)

        let key384 = P384.PrivateKey()
        let signature384 = key384.signature(for: message.span.bytes)
        let theirKey384 = try CryptoKit.P384.Signing.PublicKey(x963Representation: key384.publicKey.x963Representation)
        let theirs384 = try CryptoKit.P384.Signing.ECDSASignature(rawRepresentation: signature384.rawRepresentation)
        #expect(theirKey384.isValidSignature(theirs384, for: Data(message)))
        let ours384 = key384.publicKey.isValidSignature(signature384, for: message.span.bytes)
        #expect(ours384)
    }

    /// A hash this library doesn't define takes the generic path (the library's own hashes dispatch to specialized
    /// calls): SHA-256 under another type must sign exactly as SHA-256 does, with and without additional data.
    @Test func otherHashTypesSignAsTheirFunction() throws {
        var rng = SplitMix64(seed: 0x0DD5)
        let key256 = try P256.PrivateKey(rawRepresentation: hex(Self.p256Key).span.bytes)
        let key384 = try P384.PrivateKey(rawRepresentation: hex(Self.p384Key).span.bytes)
        for extraLength in [0, 32] {
            let digest = rng.bytes(32), extra = rng.bytes(extraLength)
            let wrapped256 = key256.signature(digest: digest.span.bytes, hashedWith: WrappedSHA256.self, additionalData: extra.span.bytes)
            let known256 = key256.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA256.self, additionalData: extra.span.bytes)
            #expect(wrapped256 == known256, "P-256, \(extraLength) bytes of additional data")
            let valid256 = key256.publicKey.isValidSignature(wrapped256, digest: digest.span.bytes)
            #expect(valid256)
            let wrapped384 = key384.signature(digest: digest.span.bytes, hashedWith: WrappedSHA256.self, additionalData: extra.span.bytes)
            let known384 = key384.signature(digest: digest.span.bytes, hashedWith: BytesCrypto.SHA256.self, additionalData: extra.span.bytes)
            #expect(wrapped384 == known384, "P-384, \(extraLength) bytes of additional data")
            let valid384 = key384.publicKey.isValidSignature(wrapped384, digest: digest.span.bytes)
            #expect(valid384)
        }
    }
}

/// SHA-256 under a type of the tests' own: a hash the library can't dispatch to a specialized signature.
struct WrappedSHA256: HashFunction {
    static var blockByteCount: Int { BytesCrypto.SHA256.blockByteCount }
    static var digestByteCount: Int { BytesCrypto.SHA256.digestByteCount }
    var hash = BytesCrypto.SHA256()

    init() {}

    mutating func update(_ bytes: RawSpan) { hash.update(bytes) }

    mutating func finalize(into digest: inout MutableRawSpan) { hash.finalize(into: &digest) }
}
