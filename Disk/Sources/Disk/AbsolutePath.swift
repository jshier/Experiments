#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public extension FilePath {
    /// The path from the root, without `.` or `..`: a relative one is the current directory's, as every tool reads what it's
    /// given. Nothing is looked up, so symbolic links stay as they are, and `..` drops the component before it.
    ///
    /// Where the current directory can't be read (it was removed), a relative path stays relative.
    var absolute: FilePath {
        guard !isAbsolute, let directory = Self.currentDirectory else { return lexicallyNormalized() }
        return directory.pushing(self).lexicallyNormalized()
    }

    /// The process's current directory.
    private static var currentDirectory: FilePath? {
        // Unsafe: `getcwd` allocates the string it returns. Safe: copied into the path, then freed, once.
        guard let path = unsafe getcwd(nil, 0) else { return nil }
        defer { unsafe free(path) }
        return unsafe FilePath(platformString: path)
    }
}
