#if canImport(Darwin)
import BytesSecretScan

// What Bytes' own operations leave of their secrets: which those are is in Operations.swift, how it's found out in BytesSecretScan.

@main
struct SecretScan {
    static func main() throws { try SecretScanner<Operation>.main() }
}
#else
@main
enum SecretScan {
    static func main() { print("SecretScan looks through memory as only macOS lets it.") }
}
#endif
