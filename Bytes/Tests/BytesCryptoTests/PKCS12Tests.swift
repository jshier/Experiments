import Bytes
import BytesCrypto
import Foundation
import Testing

/// Files that OpenSSL 3 made (`openssl pkcs12 -export`) of one certificate and its key, few iterations each.
enum PKCS12Files {
    /// RC2-40 for the certificate, triple DES for the key, SHA-1; the password isn't ASCII.
    static let legacy = file("MIIDVwIBAzCCAxYGCSqGSIb3DQEHAaCCAwcEggMDMIIC/zCCAfYGCSqGSIb3DQEHBqCCAecwggHjAgEAMIIB3AYJKoZIhvcNAQcBMBsGCiqGSIb3DQEMAQYwDQQIT+do7LT8tXQCAQWAggGwT1CK+aOJDX/xK6uZUOgtAZ+vzUMFApeMaBHcp156E+TlTW/ClK+WdEZzNNVYYerQesDdK/svQUOKmPzFtnJjAoXY2nfY6sBTlsz62QGQn56QJZHMTGdjwb4LEhqeJ0I6fhnijGbo5+n7cB3aqnnw7MVOwsSJYADVTOGq9nAVTeCtdZavoZ9ho306bfZOgxvDT9vnjAosfzMZyOnTMDI3rc5vQmzyt9rvbGYOuP3asSGEPF92dS1ZFBZ++FL18rM5RIExijlRkl61oBDMKfGXFB08c47/yoN6om7dMb3PTklVSra4/gcObNaDL9jbJjaC9YZ7WVxtOvGw4e2OkiEvFtzU94Su3H2S9al/jUYvGtn5uOlRcVzjJyzZTg1OyXvz8NDnNx23e4j0nEU19mexn8EYcvAt2VLNYFA4RRxsIZMgA1UqFs/U3Pf0/WDu+luPWWp/tGPsGtjR1lLiwrkod7gBSvm4yrl8eTt+qjgJD2b7hRjMR8EicN6yN7fvwNWcUkba8tYNCvCyHKV02UgTdFLAZ8GoT86IOMYiP9BKHXGAkvaGTO9usyABct72q2/oMIIBAQYJKoZIhvcNAQcBoIHzBIHwMIHtMIHqBgsqhkiG9w0BDAoBAqCBszCBsDAbBgoqhkiG9w0BDAEDMA0ECNPGdC0gP+R9AgEFBIGQQx4t/5Suoi5xMVHMEfD6LohIMf0mdr+sCb5Y6nHby8RCsdOm+sZ2d4oWaZIwqKeZ/1f9is4k0kl0iPnzkbmOkdIydLoWg3akXMWS6fnApNT99dpzvxNpPXB0frAjfPxc5dBZkD46wW3dr2wB+4kOkxqZSj12jV5Z4BEjB5Cpq4XkwcTM9BVFGX+t0b3cCsiYMSUwIwYJKoZIhvcNAQkVMRYEFBllcaA0EXgFyHdsqHQym1n1BYywMDgwITAJBgUrDgMCGgUABBR4w2i6f5e+arvANSyQS1D/gotKUwQQvS3dTo5ErUhXTTvdIHhsyAIBBQ==")
    /// Triple DES with two keys, RC2-128.
    static let rc2128 = file("MIIDVAIBAzCCAxYGCSqGSIb3DQEHAaCCAwcEggMDMIIC/zCCAfYGCSqGSIb3DQEHBqCCAecwggHjAgEAMIIB3AYJKoZIhvcNAQcBMBsGCiqGSIb3DQEMAQQwDQQIsth1PDTGn5oCAQGAggGwxaxMIqi8PuLH8/jZDF0svGKYq1fsn33njKgDoSCgBAvhy5q67nt1reezZfATIXtndQ9thKV7YRAGeUQT0s1wqGsm/ZU/t6KjWD7TLC8Kda1Lec6qV8MgAnHdVFKO+uAdrK81CIpUecbx8gmofTTkrK4kfsW3ZhKnphpQs/c8C6Ft1QrQE6F8p3q26/EVwq+KnVQIObyJqOovBVcLEGHGCyyuW7Lx1TDF+pUU88A5RyHxsFmKd+Um24AnoiMidhQopCMcmdTU0Gua0+Ed/nus6IsQ48ypfsVsMzcCwbAoFc16sd3pVm+eDjiiVSdJ8t90qHWSky6IOGsyadtUXmy+wOxH7zzUY/7RLJV69RuGBHDUxanmd5dp7WRsGR8xU83bzEn3cva//OOT6so1yRxzSL+nPR393JQfNDe/bPD3vZWf9nPnfPsLqnp9wztWvG0jZGnYvv8PU0fs1bEjroPxsV/Z22NovblwGAa31pmuI1fwkLOzSKMRf4+5K+lcoASVPDg5jCbkQWtBUbo6GOGoQPADJc6/KYow0iA6bgI0Mk2ny5Afw15rNFQVLldvd53FMIIBAQYJKoZIhvcNAQcBoIHzBIHwMIHtMIHqBgsqhkiG9w0BDAoBAqCBszCBsDAbBgoqhkiG9w0BDAEFMA0ECFX6E9XG/z3yAgEBBIGQFxwTKDfUW/NULJzY0BtMtmIT6H1eRugF7NZaYYcxCZvS3J1zHdW+gWAl27qKCQ8VVvZAjYOrZJSgnKacHlux8NR+iH6LsZ5q8eF5lPNEQTklV1Lq6X5QqsSxbiGnyZZq3wXljhvZDuOEfR99JPerbMC3Cff1dGm8o7PN2xEz35AYsRJ+rKxNxEXHolvO11HnMSUwIwYJKoZIhvcNAQkVMRYEFBllcaA0EXgFyHdsqHQym1n1BYywMDUwITAJBgUrDgMCGgUABBTCxoj2HFtW90yT1STt9KL2UT4ZbAQQUZMZEO3uwtpbTxTXKqD7Eg==")
    /// PBES2 with AES-256 and SHA-256, OpenSSL 3's own.
    static let now = file("MIID8QIBAzCCA6AGCSqGSIb3DQEHAaCCA5EEggONMIIDiTCCAjkGCSqGSIb3DQEHBqCCAiowggImAgEAMIICHwYJKoZIhvcNAQcBMF4GCSqGSIb3DQEFDTBRMDAGCSqGSIb3DQEFDDAjBBC+gXHqSMCnT0WB7szrmFNUAgEFMAwGCCqGSIb3DQIJBQAwHQYJYIZIAWUDBAEqBBCm62DbKbgmr3n55NGIGPiLgIIBsBoNoG3ljFph5y910Yym+jfc0XYFoPCg4Foddl6rBM5jaojdieCTUmL6uGGo1GfoGoynIzIwE6zHYK6gfI5iTxW6GIIuh79WIVbiwhJgKrhPAsnvcRb8IPwF/oogkAk29x+FeV31nZU9yDqtW/d9yvn6vAC79wTW0rWEhd7RRVaUiAQFe7YhibgfdSm95VQYyZNrLFVFSZeAKQMklngCgqjmTpxKMsJ4kbNKmvTAjS1pAR7yZQycQFTu96hdNLaO6+QE3xq+k6G27oA+wuAw0rfUc8StUv5YlIt5/ZFWZncCGLPBAWCYv5NfaDMklf22IqCHNnhaT6gvjVxU8cKynWGyObBmeL8qC7oJBjwsB2aAfCaByDkv0RnlDz+Efce3JUYDsuRm0vlhNcXrXQ3CfqYY0CTbK/Vb3Ra0skH46z3gOVIk8DMNpVWRsWoGLStulV35SYAhAH0PIoA/Av9CWBuUPPW6HUqY2My3f3F9Lv1bTT/fUb8h0n2EzjgKAkd+k9Qtf7Uw6GEMVe1I/ACd1idHTO04Gltxp7DLOaxmrMZFCr/wBpWGfrzG/iDi5ISGCjCCAUgGCSqGSIb3DQEHAaCCATkEggE1MIIBMTCCAS0GCyqGSIb3DQEMCgECoIH2MIHzMF4GCSqGSIb3DQEFDTBRMDAGCSqGSIb3DQEFDDAjBBDFFmiwYPM8c5WNrn0y+I5nAgEFMAwGCCqGSIb3DQIJBQAwHQYJYIZIAWUDBAEqBBAxnSWgGotLUWhK1EL9IMi2BIGQAcUCtNt9Oei4Iocx0kq3y1QkoteMNkD6UiEgmbd9uJpU+cxeAUSHeeIQjzDww4bf1qtlVnhiNV7FMlG2yXuH9OejYEKpdBfBxMDzi8RAQuJsFtOWro1EiSIQTGpQpb7lgkiB5DkzfcN7v7Yttz8c0rHIGD/tn5ArhboSB/YtgMy/NjmpVyoBa0XY70U9wXLxMSUwIwYJKoZIhvcNAQkVMRYEFBllcaA0EXgFyHdsqHQym1n1BYywMEgwMTANBglghkgBZQMEAgEFAAQgPkK10kbKJmjN2QzmK7LxHQSCxpq7S/apn+FlyPg2absEEKVYljfTiLqZbX3dHVSEjowCAQU=")
    /// RFC 9579's MAC.
    static let pbmac1 = file("MIIENQIBAzCCA6AGCSqGSIb3DQEHAaCCA5EEggONMIIDiTCCAjkGCSqGSIb3DQEHBqCCAiowggImAgEAMIICHwYJKoZIhvcNAQcBMF4GCSqGSIb3DQEFDTBRMDAGCSqGSIb3DQEFDDAjBBAatjjDcRpTxu44Y2FEn+9XAgEFMAwGCCqGSIb3DQIJBQAwHQYJYIZIAWUDBAEqBBCtnqzgnibc5TnSvaCTWvVdgIIBsHt+nGcnz5M2Hknl9Iw+m4CG9ubgGxdM0BJrsey9qEHzbGBZshtDvpoi39clSDWPMc9NYNFThxRzUjODPS4slQv4+bu2vSdeew0IUd2258owHnPkuweNuXajalhvYKm5XXcf+4SSKjX6WAvQQ7nvtKuUCa2KvzMuPl68Q1wX+DHJzG+Gc/A4YKYyGn6hXWXR7dBEQUo5er20MEMRxvqwjtYi8SsUwXxe2XjPHpCCqY1eZqLwJsMEZ9lRMThkv6cETW/KljSPaHt2YD4v2KhZQP0o20Nh1CWBRISqFUXzjFZHlcv7I5HjCKMGD/zImK8XfcX4aBgimtSZzUuwRvGCPGoUlCeTGuRT0nyONLCmZbZ2ZOricA9v5tWP9ITJ9lxyudJBGkYZ304cZlIVlA9StoA9laSDBTN/9hqPtvMKrk5UJNW67IsH6GwRvplZZ0C2WB7myq1SD8DrcDA9kh3M2rR0T0kTNoBTuk+qfds9oK1bwh9dgIWl2t1R4m1XGO3FQ62sp5N26FOmKy4vcpFUGVzuDIiHJoezlRjSbGEAA5NwbQr65IyJTrs78HwQfcjzujCCAUgGCSqGSIb3DQEHAaCCATkEggE1MIIBMTCCAS0GCyqGSIb3DQEMCgECoIH2MIHzMF4GCSqGSIb3DQEFDTBRMDAGCSqGSIb3DQEFDDAjBBD86XSO+qNzlxkJZjPDYeSEAgEFMAwGCCqGSIb3DQIJBQAwHQYJYIZIAWUDBAEqBBCW0mOOCNo+sBFNF1pdHrfgBIGQFbGggmz6rO3WeIpdRBFPLCOnxX2H7tXcMEZWjN++mQS5DdZnUCBUNikwv8cLcDkPu9m4uXDn8U7Zzs+jLjWwuEJW19x/XTvS1rkyms8WjPMyAjgc/D13kM4HJOAsrb7WZOI3JCrQkCt9P0VIHuYB3V0swxY5L0r9IRXg5v9jQYowcnfc7HwO+xlyZtPOSBpRMSUwIwYJKoZIhvcNAQkVMRYEFBllcaA0EXgFyHdsqHQym1n1BYywMIGLMHQwUAYJKoZIhvcNAQUOMEMwMwYJKoZIhvcNAQUMMCYEEE5XR0agNAmHlppagSMISykCAQUCASAwDAYIKoZIhvcNAgkFADAMBggqhkiG9w0CCQUABCA+FVPtkSI/84BqTs0xxaKzYNA0k5gHP23+K75rOIJ36QQQTldHRqA0CYeWmlqBIwhLKQIBBQ==")
    /// An empty password.
    static let empty = file("MIID8QIBAzCCA6AGCSqGSIb3DQEHAaCCA5EEggONMIIDiTCCAjkGCSqGSIb3DQEHBqCCAiowggImAgEAMIICHwYJKoZIhvcNAQcBMF4GCSqGSIb3DQEFDTBRMDAGCSqGSIb3DQEFDDAjBBBZgbOdWr4+U7lNzvF1/mbOAgECMAwGCCqGSIb3DQIJBQAwHQYJYIZIAWUDBAEqBBDMViVdCffAm+te7sxEWnWHgIIBsON+IlQyt3yHwupfSa6kU8/keWg0ap1yp5YQKUrdmFtM6hoTaiDpjAu12vjhR8R1hKT5qLXiLv2BGK5mREtAhGSQ11Kwv16RlDF+lQ0qk69jz1dtX5qPLSvFnS0+/jbFMjK+9fdO09co+rxsTRfICOss84nx8M9xZLewW9eo2ZHcqo8b8MYJnZNbuWF5LlOip0JxDcdhJ/kQH70qvi7JvqVpRRVJPu3qs3XWGzzyWD7St1Y06GSf6NZd8jt/NsnkcOwNKWmZIn+zJV2yTMXeBSbtYyniGsGsrDeqP5ewlZbrzgJd5IrRRuWXHMedBC7BPkT0SeQQ6jvuR52L9Zw48WRaCEdc3gmEjzYNlN4JzefxPFGgNM2frGFWR1N0S71O73+lYzjhAAc/li2i93KFb3EpXDCnKeeUc/NmtuDPGQlLCKz9H4+rq2t8LvfRXDXVhrJQLB1EW7YJWjxt/bMejFUWyot1VxSJ3A1dBEPz98sfrYXaVXIa/6IsTlm+Q9KAwO77wInFj4cifsN8Ku31y7CTV034Tffhr1h+LBfqT2qP98O3FvBGsSsk3StOF63YJzCCAUgGCSqGSIb3DQEHAaCCATkEggE1MIIBMTCCAS0GCyqGSIb3DQEMCgECoIH2MIHzMF4GCSqGSIb3DQEFDTBRMDAGCSqGSIb3DQEFDDAjBBBOcaQHbR1R7PaGfx1ypR6bAgECMAwGCCqGSIb3DQIJBQAwHQYJYIZIAWUDBAEqBBB0w5c//7bRmTwQdY1sZQ49BIGQjp3NRdsyC9mfszlkDaGhWDvtA7Fc4EbLEWQGgNNCUCxtvKrWSi41zM3kfsQkqui/toVr6GnhLDRbDqAa7KVtTCRs4kRH+GP4jy0hXLzPCftVpsYcSf4Vck8/n+5slmce5UCR67ht6aiKV/IGX15LbRg+oA0VzEnJArws+get9X2M3QpTn9K6aFE/5ycZZP8sMSUwIwYJKoZIhvcNAQkVMRYEFBllcaA0EXgFyHdsqHQym1n1BYywMEgwMTANBglghkgBZQMEAgEFAAQgW54JAVgLjG8qbCku0onTVkQFLPRAcqVh8gpTJrwQziwEECR0qd5t/2P5gRaYLpa8lVQCAQI=")
    /// Nothing encrypted, SHA-512's MAC.
    static let clear = file("MIIDJAIBAzCCArYGCSqGSIb3DQEHAaCCAqcEggKjMIICnzCCAcAGCSqGSIb3DQEHAaCCAbEEggGtMIIBqTCCAaUGCyqGSIb3DQEMCgEDoIIBbTCCAWkGCiqGSIb3DQEJFgGgggFZBIIBVTCCAVEwgfigAwIBAgIUWBXc4ohlzAIcS/QlZTRZwRoflpgwCgYIKoZIzj0EAwIwDzENMAsGA1UEAwwEcDI1NjAeFw0yNjEyMjQwOTE4MTJaFw0yNzAxMjMwOTE4MTJaMA8xDTALBgNVBAMMBHAyNTYwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASsrlRR3o5ToqqGmNKEAtH07Qvcy2H5xWW6rudwro9afJUAwYvfxe6Gw4JuYPTwlWMTkwpGp3oXCmtWF67t+lbKozIwMDAdBgNVHQ4EFgQUlC3pFYbnJJb0ceiUMnWCt+5SKNwwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNIADBFAiEA7DCAXI+qr2P4uOXulzvfrqAUl2eU2AzAPYeGeN8B8ykCIAn7XrAYqgZhnZAbnBeseTywdcCHx3TCgHGfWyFkvakKMSUwIwYJKoZIhvcNAQkVMRYEFBllcaA0EXgFyHdsqHQym1n1BYywMIHYBgkqhkiG9w0BBwGggcoEgccwgcQwgcEGCyqGSIb3DQEMCgEBoIGKMIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg2Eq+uUdJkvJE8hQOfkSVfe55pdOc1QgS4GP56ZDnCVuhRANCAASsrlRR3o5ToqqGmNKEAtH07Qvcy2H5xWW6rudwro9afJUAwYvfxe6Gw4JuYPTwlWMTkwpGp3oXCmtWF67t+lbKMSUwIwYJKoZIhvcNAQkVMRYEFBllcaA0EXgFyHdsqHQym1n1BYywMGUwUTANBglghkgBZQMEAgMFAARAEeuf5I3Bv5kuM8GSuJ1YACPQPNLSs7cAX9BgCfQFCwe3CgUpsCxrSo/6VFEdTyPoZJ4chVoLAa9EaQL8pZvfegQQdlAhrA44N4z6dVZMt4hKGA==")
    static let key = file("MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg2Eq+uUdJkvJE8hQOfkSVfe55pdOc1QgS4GP56ZDnCVuhRANCAASsrlRR3o5ToqqGmNKEAtH07Qvcy2H5xWW6rudwro9afJUAwYvfxe6Gw4JuYPTwlWMTkwpGp3oXCmtWF67t+lbK")
    static let certificate = file("MIIBUTCB+KADAgECAhRYFdziiGXMAhxL9CVlNFnBGh+WmDAKBggqhkjOPQQDAjAPMQ0wCwYDVQQDDARwMjU2MB4XDTI2MTIyNDA5MTgxMloXDTI3MDEyMzA5MTgxMlowDzENMAsGA1UEAwwEcDI1NjBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABKyuVFHejlOiqoaY0oQC0fTtC9zLYfnFZbqu53Cuj1p8lQDBi9/F7obDgm5g9PCVYxOTCkanehcKa1YXru36VsqjMjAwMB0GA1UdDgQWBBSULekVhucklvRx6JQydYK37lIo3DAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIQDsMIBcj6qvY/i45e6XO9+uoBSXZ5TYDMA9h4Z43wHzKQIgCftesBiqBmGdkBucF6x5PLB1wIfHdMKAcZ9bIWS9qQo=")

    static let all: [(name: String, file: [UInt8], password: String)] = [
        ("legacy", legacy, "pässwörd€"), ("rc2128", rc2128, "secret"), ("now", now, "secret"), ("pbmac1", pbmac1, "secret"), ("empty", empty, ""), ("clear", clear, "secret"),
    ]

    private static func file(_ text: String) -> [UInt8] { [UInt8](Data(base64Encoded: text) ?? Data()) }
}

@Suite struct PKCS12Tests {
    private func open(_ file: [UInt8], _ password: String?) throws(BytesError) -> PKCS12 {
        guard let password else { return try PKCS12(file.span.bytes, password: nil) }
        return try PKCS12(file.span.bytes, password: Array(password.utf8).span.bytes)
    }

    @Test(arguments: PKCS12Files.all.map(\.name)) func opens(_ name: String) throws {
        let (_, file, password) = try #require(PKCS12Files.all.first { $0.name == name })
        var bundle = try open(file, password)
        #expect(bundle.certificates == [PKCS12Files.certificate])
        #expect(bundle.privateKeys == [PKCS12Files.key])
        bundle.clearPrivateKeys()
        #expect(bundle.privateKeys.isEmpty)
        #expect(throws: BytesError.mismatch) { _ = try open(file, password + "x") }
    }

    /// No password opens what an empty one protects, and nothing else.
    @Test func withoutPassword() throws {
        #expect(try open(PKCS12Files.empty, nil).privateKeys == [PKCS12Files.key])
        #expect(throws: BytesError.mismatch) { _ = try open(PKCS12Files.now, nil) }
    }

    /// Every cut fails, and none traps; a changed byte fails too, except in what the MAC doesn't cover and nothing reads.
    @Test(arguments: PKCS12Files.all.map(\.name)) func damaged(_ name: String) throws {
        let (_, file, password) = try #require(PKCS12Files.all.first { $0.name == name })
        for count in 0..<file.count {
            #expect(throws: BytesError.self) { _ = try open(Array(file.prefix(count)), password) }
        }
        for index in file.indices {
            var changed = file
            // (Not the high bits, which would make more iterations of the MAC's few.)
            changed[index] ^= 1
            guard let bundle = try? open(changed, password) else { continue }
            #expect(bundle.certificates == [PKCS12Files.certificate] && bundle.privateKeys == [PKCS12Files.key], "byte \(index)")
        }
    }

    // MARK: Files made here

    private static func der(_ tag: UInt8, _ contents: [UInt8]...) -> [UInt8] {
        let contents = contents.flatMap(\.self)
        let length: [UInt8] = switch contents.count {
        case ..<128: [UInt8(contents.count)]
        case ..<256: [0x81, UInt8(contents.count)]
        default: [0x82, UInt8(contents.count >> 8), UInt8(contents.count & 255)]
        }
        return [tag] + length + contents
    }

    private static let data = der(0x06, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01])

    /// A file of one safe with these bags, neither encrypted nor authenticated.
    private static func file(_ bags: [UInt8]...) -> [UInt8] {
        let safe = der(0x30, data, der(0xA0, der(0x04, der(0x30, bags.flatMap(\.self)))))
        return der(0x30, der(0x02, [3]), der(0x30, data, der(0xA0, der(0x04, der(0x30, safe)))))
    }

    /// `1.2.840.113549.1.12.10.1.KIND`'s bag.
    private static func bag(_ kind: UInt8, _ value: [UInt8]) -> [UInt8] {
        der(0x30, der(0x06, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, kind]), der(0xA0, value))
    }

    /// Bags within bags are read, to a depth.
    @Test func nested() throws {
        let key = Self.bag(1, PKCS12Files.key)
        #expect(try open(Self.file(key), nil).privateKeys == [PKCS12Files.key])
        var nested = key
        for _ in 0..<4 { nested = Self.bag(6, Self.der(0x30, nested)) }
        #expect(try open(Self.file(nested, key), nil).privateKeys == [PKCS12Files.key, PKCS12Files.key])
        #expect(throws: BytesError.limitExceeded) { _ = try open(Self.file(Self.bag(6, Self.der(0x30, nested))), nil) }
    }

    /// What's wrong with the file isn't blamed on the password, and no file has too much work done for it.
    @Test func malformedOrDemanding() {
        let pbes2 = Self.der(0x06, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0D])
        let noParameters = Self.der(0x30, Self.der(0x30, pbes2, Self.der(0x05)), Self.der(0x04, [UInt8](repeating: 0, count: 16)))
        #expect(throws: BytesError.invalidValue) { _ = try open(Self.file(Self.bag(2, noParameters)), "secret") }
        #expect(throws: BytesError.invalidValue) { _ = try PrivateKeyPEM.decrypt(noParameters.span.bytes, password: Array("secret".utf8).span.bytes) }
        // Triple DES by PKCS #12's own way, three digests to a key and vector, 4,000,000 iterations each.
        let scheme = Self.der(0x06, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x01, 0x03])
        let parameters = Self.der(0x30, Self.der(0x04, [1, 2, 3, 4]), Self.der(0x02, [0x3D, 0x09, 0x00]))
        let demanding = Self.der(0x30, Self.der(0x30, scheme, parameters), Self.der(0x04, [UInt8](repeating: 0, count: 16)))
        #expect(throws: BytesError.limitExceeded) { _ = try open(Self.file(Self.bag(2, demanding)), "secret") }
    }

    @Test func notOne() {
        #expect(throws: BytesError.invalidValue) { _ = try open(Array("-----BEGIN CERTIFICATE-----".utf8), "secret") }
        #expect(throws: BytesError.self) { _ = try open(PKCS12Files.key, "secret") }
    }
}
