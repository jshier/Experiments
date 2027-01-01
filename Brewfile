# Homebrew formulae the Tools and the test-data generators use. Tools/doctor reports what's missing
# (`brew bundle check --verbose`); install them with `brew bundle --file Brewfile` when you choose to.

brew "llvm"        # llvm-mca, opt, llc (keg-only): Tools/mca, IR experiments
brew "jq"          # JSON: Tools/toolchain, counters, bench-table
brew "yq"          # mikefarah's yq: XML/YAML/TOML for Tools/counters, profile, remarks
brew "hyperfine"   # command-line benchmarking
brew "coreutils"   # gtimeout, gdate (ns), gnumfmt
brew "lz4"         # test-data's swift-help-lz4 generator
brew "xz"          # test-data's nativezip-lzma generator
brew "python"      # python3 3.14 or later: test-data's nativezip-formats and archive-coverage generators
brew "gh"          # GitHub: compiler bug searches, PRs
brew "shellcheck"  # linting the Tools
brew "mise"        # Unwrap's tasks (Unwrap/mise.toml): build, test, archive, bench, icons
brew "container"   # Apple's Linux containers: Tools/linux (Swift on Linux arm64, swift.org's images)

# What swurl is compared with and tested against (swurl/compare, swurl/servers, its parity tests).
brew "curl"        # keg-only: /opt/homebrew/opt/curl/bin/curl
brew "nginx"       # swurl/servers
brew "caddy"       # HTTP/3 in front of Firewalk, for the live tests
brew "wget"
brew "xh"          # Rust's reqwest

# Image decoders and programs that ImageComparison compares BytesImage with.
brew "libpng"
brew "libspng"
brew "little-cms2" # color management: ./compare color
brew "imagemagick"
brew "vips"
brew "ffmpeg"

# What the other comparisons measure against: languages of rivals, codecs, crypto, archive tools (Unwrap/Scripts/compare-tools builds four that aren't here).
brew "rust"        # HTTP, JSON, PNG, WebSocket, WebTransport, swurl's libraries
brew "go"          # webtransport-go
brew "zig"         # hparse
brew "aws-lc"      # keg-only: CryptoComparison
brew "simdutf"     # Base64
brew "zlib-ng"     # DEFLATE
brew "unxip"
brew "plzip"

# Unarchivers and decompressors the archive work compares against (NativeArchives/RESULTS.md): output
# item by item, then time.
brew "sevenzip"    # 7zz: 7z, and every other format it reads
brew "libarchive"  # a current bsdtar and bsdcpio (keg-only: /opt/homebrew/opt/libarchive/bin)
brew "gnu-tar"     # gtar
brew "tnef"        # winmail.dat: test-data's tnef-samples, and the comparison
brew "unzip"       # Info-ZIP's current unzip (keg-only: /opt/homebrew/opt/unzip/bin)
brew "pigz"        # parallel gzip
brew "pbzip2"      # parallel bzip2
brew "ouch"        # a multi-format Rust unarchiver
brew "unar"        # The Unarchiver's unar and lsar
brew "zstd"        # zstd, pzstd
brew "brotli"
brew "libdeflate"  # libdeflate-gunzip
brew "lhasa"       # lha: LHA and LZH
brew "cabextract"  # Microsoft cabinets
brew "gcab"        # makes cabinets (MSZIP, stored) for test data
brew "dpkg"        # dpkg-deb: Debian packages, made and unpacked
brew "rpm"         # rpmbuild and rpm2cpio: RPM packages, made and unpacked
