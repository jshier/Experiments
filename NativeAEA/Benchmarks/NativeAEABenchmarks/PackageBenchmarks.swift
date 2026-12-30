import Benchmark
import BytesBenchmarkCores
import BytesTestSupport
import Disk
import Foundation
import NativeAEA

/// Debian and RPM packages and `ar` archives of many small files: the cost per entry (mallocs don't grow with the
/// entries: compare the 1,000- and 10,000-file rows) and of opening a package. Fixtures are made on first use in the
/// temporary directory: debs with the system's `tar` and `ar` members written here, RPMs with `rpmbuild` (Homebrew's
/// rpm: without it their rows fail in setup).
enum PackageFixtures {
    enum Format: String, CaseIterable {
        case deb, ar, rpm4, rpm6

        var fileName: String {
            switch self {
            case .deb: "files.deb"
            case .ar: "files.a"
            case .rpm4: "files-v4.rpm"
            case .rpm6: "files-v6.rpm"
            }
        }
    }

    static func arMember(_ name: String, _ data: [UInt8]) -> [UInt8] {
        func field(_ text: String, _ width: Int) -> [UInt8] { Array(text.utf8) + [UInt8](repeating: 0x20, count: width - text.utf8.count) }
        var bytes = field(name, 16) + field("1577970245", 12) + field("0", 6) + field("0", 6) + field("100644", 8)
        bytes += field(String(data.count), 10)
        bytes += [0x60, 0x0A]
        bytes += data
        if data.count & 1 != 0 { bytes.append(0x0A) }
        return bytes
    }

    /// The package of `count` files of 1–3 KB in 10 directories, made if missing.
    static func file(_ format: Format, files count: Int) throws -> FilePath {
        let directory = StreamFixtures.directory.appending(path: "package-\(count)")
        let package = directory.appending(path: format.fileName)
        if FileManager.default.fileExists(atPath: package.path) { return FilePath(package.path) }
        let tree = directory.appending(path: "tree")
        for index in 0..<count {
            let folder = tree.appending(path: "d\(index % 10)")
            if index < 10 { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            try Data(SampleBytes.text(1_000 + index % 2_000, seed: UInt64(index))).write(to: folder.appending(path: "f\(index).txt"))
        }
        switch format {
        case .deb:
            _ = try ExternalTool.run("/usr/bin/tar", ["-c", "-z", "--format", "gnutar", "-f", "../data.tar.gz", "."], in: tree)
            try Data("Package: files\nVersion: 1\n".utf8).write(to: directory.appending(path: "control"))
            _ = try ExternalTool.run("/usr/bin/tar", ["-c", "-z", "--format", "gnutar", "-f", "control.tar.gz", "control"], in: directory)
            var bytes = Array("!<arch>\n".utf8) + arMember("debian-binary", Array("2.0\n".utf8))
            for name in ["control.tar.gz", "data.tar.gz"] {
                bytes += try arMember(name, [UInt8](Data(contentsOf: directory.appending(path: name))))
            }
            try Data(bytes).write(to: package)
        case .ar:
            var bytes = Array("!<arch>\n".utf8)
            for index in 0..<count {
                bytes += try arMember("f\(index).o", [UInt8](Data(contentsOf: tree.appending(path: "d\(index % 10)/f\(index).txt"))))
            }
            try Data(bytes).write(to: package)
        case .rpm4, .rpm6:
            let spec = directory.appending(path: "files.spec")
            try Data("""
            Name: files
            Version: 1
            Release: 1
            Summary: files
            License: MIT
            BuildArch: noarch
            %description
            files
            %install
            mkdir -p %{buildroot}/opt/files
            cp -R \(tree.path)/. %{buildroot}/opt/files/
            %files
            /opt/files

            """.utf8).write(to: spec)
            let version = format == .rpm4 ? "4" : "6"
            _ = try ExternalTool.run(
                "/opt/homebrew/bin/rpmbuild",
                ["-bb", spec.path, "--define", "_rpmformat \(version)", "--define", "_topdir \(directory.path)/rpm\(version)",
                 "--define", "_binary_payload w6.gzdio", "--define", "__os_install_post %{nil}"],
                in: directory
            )
            let built = directory.appending(path: "rpm\(version)/RPMS/noarch/files-1-1.noarch.rpm")
            try FileManager.default.moveItem(at: built, to: package)
        }
        return FilePath(package.path)
    }
}

func packageBenchmarks() {
    let metrics: [BenchmarkMetric] = [.wallClock, .cpuTotal, .instructions, .cycles, .peakMemoryResident, .mallocCountTotal]
    let rows = PackageFixtures.Format.allCases.flatMap { format in
        [1_000, 10_000].flatMap { count in [MeasuredCores.one, .eightAndTwo].map { (format, count, $0) } }
    }
    for (format, count, cores) in rows {
        Benchmark(
            // No spaces: these rows have malloc thresholds (package-benchmark#373).
            "Package-\(format.rawValue)-\(count)files\(cores.suffix)",
            configuration: .init(
                metrics: metrics,
                warmupIterations: 1,
                maxDuration: .seconds(3),
                maxIterations: 3,
                thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: cores.tolerance(8, perCore: 13)])],
                setup: {
                    _ = try PackageFixtures.file(format, files: count)
                    Fixtures.removeOutput()
                },
                teardown: { Fixtures.removeOutput() }
            )
        ) { (benchmark: Benchmark) async throws in
            let path = try PackageFixtures.file(format, files: count)
            let options = AEAExtractionOptions(resources: cores.resources)
            let package = format == .deb ? try DebianPackage(path: path) : nil
            let archive = package == nil ? try StreamArchive(path: path) : nil
            defer {
                package?.close()
                archive?.close()
            }
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                let destination = try Destination(FilePath(Fixtures.output.appending(path: "package-\(UUID().uuidString)").path))
                defer { destination.close() }
                if let package {
                    try await blackHole(package.extract(into: destination, options: options))
                } else {
                    try await blackHole(archive!.extract(into: destination, options: options))
                }
            }
        }
    }
    for format in PackageFixtures.Format.allCases {
        Benchmark(
            "Package-open-\(format.rawValue)",
            configuration: .init(
                metrics: [.instructions, .cycles, .mallocCountTotal, .wallClock],
                maxDuration: .seconds(1),
                thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p90: 8])],
                setup: { _ = try PackageFixtures.file(format, files: 1_000) }
            )
        ) { (benchmark: Benchmark) throws in
            let path = try PackageFixtures.file(format, files: 1_000)
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations {
                if format == .deb {
                    try DebianPackage(path: path).close()
                } else {
                    try StreamArchive(path: path).close()
                }
            }
        }
    }
}
