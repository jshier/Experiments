internal import Foundation
internal import Security

/// The RSA rows' keys: made once with `openssl genrsa -traditional`, for these rows only. Every row and every library has the same one, and no process waits seconds for Security to make a key of 4,096
/// bits, as each did until 2026-12-30.
enum RSAKeys {
    /// The key of `bits` in its PKCS #1 form.
    static func der(bits: Int) -> [UInt8] {
        let text = switch bits {
        case 2048: key2048
        case 3072: key3072
        case 4096: key4096
        default: preconditionFailure("no RSA key of \(bits) bits")
        }
        return Array(Data(base64Encoded: text, options: .ignoreUnknownCharacters)!)
    }

    /// The same as Security has it.
    static func security(bits: Int) -> SecKey {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        return SecKeyCreateWithData(Data(der(bits: bits)) as CFData, attributes, nil)!
    }

    private static let key2048 = """
    MIIEpAIBAAKCAQEAxQ0n3jhknmGnRhsW1upsBG68YhXMOPT3OJRl/L+5KqGL+KCsqOeTQoQ6I7hWqpl8U6+e/UiSOwajCzsrC8Ijp/fWAZpICGxEvValwaQMQHeqmqOi1ASPG+M4GnkpgvkHTnfG29dsn8MGmgFz
    yFV1PBcNnZzhNAx8osg8PlAoQdPVRwlMpoztDvt81StWEKVM371lUCmHpjjsC47+QAiA9+FpzgaYsWHRfHGX7ukRDYIzpkpW5oWxVFczW+WcvcLqaLYQShjxjm0o5IYINJ2OBHTvD+Q9QqyNDYnK3p8Qq2VY5KYJ
    4V/k61VHlTNq3qOuolIiL/f90j65v3rmezxgzwIDAQABAoIBACx3AgKSnh3hMlJPBZHclyBO7qKBgbJukKTLU9I7XyjACGpDs4Jvsxqk5MuvqprXhKcLr6g+6oR4RG1h3h5Koioicj+tVUjVSZOiDEhMYNlhR3Wa
    rEEEgFiOJthOc/ASirQJsi1kiKXqZ8BzyHEx24ECQLfKsUTB9pPy9CkphFQJ92m5RmGvU/+ch4zp2Wo0+/VvTxvmlhVHmRK/f1wcW8dkyKjw452Hsnk5ehK2gferNOpwMhqDdKQ9QSha9l1F8wsu+yn5zd+PKD4L
    WkDZZILuh4R/s4wERRAoCBsot11TCOcqs29BOs9IYXeN6QF38MEHimbDWbHWRfrB+t7decECgYEA/gtJwrnJtN9TYrvijHHmH5x2+Ip359YqSsqHaW8SJGoeY5YHxoGqVLf5U5piyBQRwWqq/rTsP45xkhg5iAm2
    1iD8jLOS8TeqV4+Ah70AXLH9lQJlL3qjtld4L7ZkSWLFySqjH4BIpLFGWNhwGwRH4P9Qj/Z9ZvlsrOJetbFilkECgYEAxpGJebkCKrX2K63HFMPc3trr2HwYBIL8j120IgtLuQX+Fm9c69nZm1bv2CtZe1HTLTZi
    TluNDBhQtRVP2qOUSIn9YiljbPvIqdww2fgOqItXCJIO58WYzVskditf5Gz11ZJttmMfOuLelE6gHAbUsptFk+GP1sN+hTmM2vke0w8CgYEAxCafGzUsYvWUgsWjVOGU14+N5LW1g1I/cWQTTfsuvOMa97Wd502y
    4Jr0bfLklqu4Uek0glnbl+86DZ2avkkR3R+3IER/DrT2V4k7qpLqNqhPrcAdtJ0yztWWvPBNWsRjBsJfFTGN5WvjbzIezR1vCnDYGXAuv1WS7aITkqKWBoECgYBoGaiPDfUa2yZho8s5Ea3bj74RUo1s4Bb0OlXT
    e0SJjaC1tlBqvV0d2SgIlkFlK3Kgw2AqYEjDzIOTS8b/gr6cgOs76SLc4etDUdKykx9sMRDBx4DU9Xy0PFITOY4ePRlsjEXEVpbq0kGKUuYRi2s677g8XQaBux+7TH6R1gTY9QKBgQDRiPYm/6N+Kqgm7F4s+eBR
    rKrlaYnbFa/SqvP11DHGF+LENb2dA4DOASbaJSR5Kq/qNMQbC70IQwIZfUHj6SZE5lAS2jmj6QwbgAswVJFKDwV3DWhy45WsWaQICBpRJOFaVJDkb7D341z8X1QgpEBDVskZiuu985Sk4kqKrDfILA==
    """
    private static let key3072 = """
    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
    """
    private static let key4096 = """
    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
    """
}
