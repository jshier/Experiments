import Darwin

// Where the measured uploads go (`../../../servers`): reads each body to its end, then answers with its length. nginx can't: it
// answers before it has read a body, which some clients take as the end of the upload, or keeps the body in memory or a file.
let server = Server(["/small"], port: UInt16(CommandLine.arguments[1])!, countsBodies: true)
while true { pause() }
