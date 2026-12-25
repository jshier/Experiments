/// A throwaway key in PKCS #12, as OpenSSL 3 writes it with `-legacy`: triple DES for the key, RC2 for the certificate (`PKCS12Tests` has it too).
enum PKCS12Fixture {
    static let password = "pässwörd€"
    static let file = """
    MIIDVwIBAzCCAxYGCSqGSIb3DQEHAaCCAwcEggMDMIIC/zCCAfYGCSqGSIb3DQEHBqCCAecwggHjAgEAMIIB3AYJKoZIhvcNAQcBMBsGCiqGSIb3DQEMAQYwDQQIT+do7LT8tXQCAQWA\
    ggGwT1CK+aOJDX/xK6uZUOgtAZ+vzUMFApeMaBHcp156E+TlTW/ClK+WdEZzNNVYYerQesDdK/svQUOKmPzFtnJjAoXY2nfY6sBTlsz62QGQn56QJZHMTGdjwb4LEhqeJ0I6fhnijGbo\
    5+n7cB3aqnnw7MVOwsSJYADVTOGq9nAVTeCtdZavoZ9ho306bfZOgxvDT9vnjAosfzMZyOnTMDI3rc5vQmzyt9rvbGYOuP3asSGEPF92dS1ZFBZ++FL18rM5RIExijlRkl61oBDMKfGX\
    FB08c47/yoN6om7dMb3PTklVSra4/gcObNaDL9jbJjaC9YZ7WVxtOvGw4e2OkiEvFtzU94Su3H2S9al/jUYvGtn5uOlRcVzjJyzZTg1OyXvz8NDnNx23e4j0nEU19mexn8EYcvAt2VLN\
    YFA4RRxsIZMgA1UqFs/U3Pf0/WDu+luPWWp/tGPsGtjR1lLiwrkod7gBSvm4yrl8eTt+qjgJD2b7hRjMR8EicN6yN7fvwNWcUkba8tYNCvCyHKV02UgTdFLAZ8GoT86IOMYiP9BKHXGA\
    kvaGTO9usyABct72q2/oMIIBAQYJKoZIhvcNAQcBoIHzBIHwMIHtMIHqBgsqhkiG9w0BDAoBAqCBszCBsDAbBgoqhkiG9w0BDAEDMA0ECNPGdC0gP+R9AgEFBIGQQx4t/5Suoi5xMVHM\
    EfD6LohIMf0mdr+sCb5Y6nHby8RCsdOm+sZ2d4oWaZIwqKeZ/1f9is4k0kl0iPnzkbmOkdIydLoWg3akXMWS6fnApNT99dpzvxNpPXB0frAjfPxc5dBZkD46wW3dr2wB+4kOkxqZSj12\
    jV5Z4BEjB5Cpq4XkwcTM9BVFGX+t0b3cCsiYMSUwIwYJKoZIhvcNAQkVMRYEFBllcaA0EXgFyHdsqHQym1n1BYywMDgwITAJBgUrDgMCGgUABBR4w2i6f5e+arvANSyQS1D/gotKUwQQ\
    vS3dTo5ErUhXTTvdIHhsyAIBBQ==
    """
}
