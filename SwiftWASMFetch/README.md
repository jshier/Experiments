# SwiftWASMFetch

A Swift wrapper for the web Fetch API, compiled to WebAssembly and run in a JavaScript environment through
[JavaScriptKit](https://github.com/swiftwasm/JavaScriptKit).

```swift
import SwiftWASMFetch

let response = try await fetch("http://localhost:8080/get")
print(response.status, response.header("Content-Type") ?? "", try await response.text())
```

## Setup

Xcode's toolchain can't target WebAssembly, so this package uses the open-source 6.4.3 release (`.swift-toolchain`
names its `Tools/toolchains.json` entry) and the Swift SDK for exactly that version:

```sh
Tools/toolchain install swift-6.4.3
Tools/toolchain swift-6.4.3 -- swift sdk install \
    https://download.swift.org/swift-6.4.3-release/wasm-sdk/swift-6.4.3-RELEASE/swift-6.4.3-RELEASE_wasm.artifactbundle.tar.gz \
    --checksum 5f24408dc9737ce4cb23b7e3ed4306cabfa02cc02f22ab260b14579b955d4b12
```

Node (with a global `fetch`) runs the demo, and Firewalk serves the endpoints on `localhost:8080`.

## Running

```sh
./run                 # build, package with PackageToJS, npm install the WASI shim once, run run.mjs
./run http://host:port
```

`run.mjs` loads `.build/plugins/PackageToJS/outputs/Package`, calls the `swiftFetch(url)` that `FetchDemo` installs,
and checks `/get` (200, JSON), `/status/404` (resolves, `ok` false), and a refused connection (rejects with
`FetchError`); exit 1 if a check fails.

Building alone: `../Tools/toolchain swift-6.4.3 -- swift build --swift-sdk swift-6.4.3-RELEASE_wasm`.
