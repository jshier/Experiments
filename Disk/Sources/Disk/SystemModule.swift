// `FilePath`, `FileDescriptor`, and `Errno` for Disk and every module that imports it: Apple's `System` where it
// exists (macOS: the module the app and the SDK's other APIs use), swift-system's `SystemPackage` elsewhere (Linux,
// whose toolchain has no `System`). The two have the same API but different types, so one module is chosen here and
// no other file chooses. (A file importing `SystemPackage` too would see two `FilePath`s: none should.)
#if canImport(System)
@_exported public import System
#else
@_exported public import SystemPackage
#endif
