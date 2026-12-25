/// A key pair made for these tests, and what other tools made with it.
package enum TestKeys {
    package static let privateKey = """
    -----BEGIN PRIVATE KEY-----
    MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgwggSkAgEAAoIBAQCem1/H8bJ/YODe
    8EcjuakApj2alC1Rq2+MDl7jJkpd3GdSrt5x6rPEnihni2Px3je4uZqmeRlaHG7B
    5Ke4mNjGKQW4LnnX+WdB7ehZVRDAYcwjXLNz5fqTAgV3rDr1/tFgwqrELYRdajIV
    /lWD10yCSzwckSHlTNQBec8WCNKyYU0hXVtkGGXn8rVzCtBr+awitacEhpRaww3c
    YKkPmJRbM4wgseoDIzDCnO0wItQD9fkCHtfrGS797a8Be/J0oWlzzBB8WLJqvEhr
    ohKUERY4LSAHdqrsiLjQHzGKyVaKTCT2Q3VRmbhhnl/gCi4CcNUG6HQiEy/CvOSm
    xQxN0e3PAgMBAAECggEAGSkJWweCyxAhkVwefOgBNk1+LPJf9LpfD0xhow5k8lok
    uIoYVuE7iUTpoJtidxugTUPW6PJW944rx8MFFD8y9s8fzXrvReKWOHA20U0G7kMq
    sLAOS6QU9D3Ng5F6fPbiXMN6IXVzBPqesrx48QQ2FTPoIkP8/jS01lMYwHm/1XS4
    FVGXNHgAu50d0Bv2ruQOp/jK4TG+KePBmXz3M8ZeQtE43j6UizR7h6LwguA2EwuG
    YpD40S+QyCB0ahYkqug2M8O9Bw7wB+BQ+gxM5zkWyFJgu1E0f46hQZ4xO5dwvewg
    /kM5w3F+apz/oBZloiiSjo/pWP8+krW5jRAAYB0yiQKBgQDKr+y78hAYxZw1qWcR
    8Zv8wHTWl5CvAXSULScbo4uJpr5A5eT8lDXwwP9IeoZdi87hoi7R9zs29jE8+aVd
    Y4jzeqh/EnyA90oJoTzJz2dmXCpFFdGp4X5dYSZIfS+XiMQBUnPr7U2dy1vA9om/
    LJ2U4IS1+QHqRqtSEdVkEJtd6wKBgQDIU0Z4TuFsU2rYNQXAwVSowluqj/Xrf1xk
    bYnb8C2HPZxMRNHVN3sdpQSLMfpOaoVVXAetcyfmOfSGlisCArfTOaF+Dki5xCOV
    TWnZX1n2WRbZQrViNRQrm4GV9/jm1rrqhuvYc47QW/LM0UVkLP9eFNAbesvsmeGM
    mnaFRz7irQKBgD+YcWwLKHfNURUZQQjFSU9Fx6MpTTFMAJsZi8LFTtvy4JEWUQHb
    Mw2GUNMZ9pzVaCUtsQkaTI8TMiHSpsslluvmWYX9c+k3LhjVaXBczjG0y2J/1Rg7
    c12zRMLL3KnsNKvBhjPJcmgHTZO/BztfsVXsGFfMeIhcghavF8hc2ZLfAoGBAJMy
    famRbJrIgM31yBBm/uoyRmEB/1XX8+/nfVEbHpktcFeqifT+G30g8EHHq4FLTEX4
    pbuRzlOhakgqt9d2X9TZmAykOlQmB2+BvrF3GwelVuC138oV7ohMb9/eogoc5qPG
    GC6oWtxHdBWEAFUnq01aRcCrboSgXdeO+F/ehhrRAoGBAL0oKXlTUPu/JO59dxY9
    ParRrt+KnER8J/+jrVnsQ9H1bTWgYah3e4gZgd/7Be23HHUAcLCsbl6LbsaRZKmd
    Zo+u9jyigVaO+omPCAlE2TWBRPyYmiBUYlJRFzGf5xI5Yh1Aw/xMl6Ra8IpVRi2X
    IEYlpXPxxFdGzuwO7mep+wtT
    -----END PRIVATE KEY-----
    """

    package static let publicKey = """
    -----BEGIN PUBLIC KEY-----
    MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAnptfx/Gyf2Dg3vBHI7mp
    AKY9mpQtUatvjA5e4yZKXdxnUq7eceqzxJ4oZ4tj8d43uLmapnkZWhxuweSnuJjY
    xikFuC551/lnQe3oWVUQwGHMI1yzc+X6kwIFd6w69f7RYMKqxC2EXWoyFf5Vg9dM
    gks8HJEh5UzUAXnPFgjSsmFNIV1bZBhl5/K1cwrQa/msIrWnBIaUWsMN3GCpD5iU
    WzOMILHqAyMwwpztMCLUA/X5Ah7X6xku/e2vAXvydKFpc8wQfFiyarxIa6ISlBEW
    OC0gB3aq7Ii40B8xislWikwk9kN1UZm4YZ5f4AouAnDVBuh0IhMvwrzkpsUMTdHt
    zwIDAQAB
    -----END PUBLIC KEY-----
    """

    /// `printf 'user: mario\npwd:  rossi\nts:   1700000000' | openssl pkeyutl -encrypt -pubin -pkeyopt rsa_padding_mode:oaep | base64`
    package static let token = """
    kDMLlWtKZIHjNDa3gEw16nV4uJFJOXEQGMQt2gTWz7NmJ6ygpxUqW5ebFRAyzM9/4UkVUegJvQv5LoNndOrgU3HlB4d2rNcsjLxdJ2RFZ29y8AYhjr3gxqxVmvmO1LCKfHvNw3QrlcEuctYo2fum4jensWLYWr7ZDuViZLxg
    cZAn4LVAcX5B+uBtXujP+AJjAdp2vLvooffcTihpme7+ZLq6AKJiJanqddbb9sHftQxMzJ72XeJYzSDvC2eTUOy3ahNuYe9yAFL1MVWQIOkFDPVvz/6B3hf5k9SLihKHcEpKriT/INqgaL8//fCW4Ok7xrOHzPoop8RZhbt7
    elUPgw==
    """

    /// `mario` with `rossi`, and `anna` with `p@ss,word: 1` (`printf '{NAME}PASSWORD' | shasum -a 256`).
    package static let users = """
    # name,hash
    mario,bf7a49a846d44b454a5d11e7acfaf13d138bbe0b7483aa3e050879700572709b
    broken line
    luigi,0000
    anna,ef869a267eb10eda8c946628b8633e91be4d0a6ade9748ae45eb6ac130cf2189

    """
}
