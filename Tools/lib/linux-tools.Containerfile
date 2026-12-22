# The image `Tools/linux swift` and `shell` build in: swift.org's full image (BASE) plus what the packages' tests and
# benchmarks need that it lacks. Tagged experiments-swift:BASE_TAG-tools-HASH (HASH: this file's), built on demand.
#
# - Reference C libraries' headers (BytesCompression's system library targets): bzip2 (CBZip2) and libdeflate
#   (CLibDeflate); libxxhash, for XXH64, which Ubuntu's libzstd doesn't export (BytesReferenceCodecs). zlib, zstd, xz,
#   and brotli's are in the base image already.
# - Reference tools tests compare with or make fixtures with where they exist on Linux (`ExternalTool`): Info-ZIP's
#   zip and unzip, libarchive's bsdtar, cpio, xz, bzip2, zstd, brotli, lz4,
#   ncompress's compress, openssl. Apple's own tools (aa, ditto, xar,
#   xip, hdiutil) have no Linux build: their tests skip.
ARG BASE
FROM ${BASE}
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        libbz2-dev libdeflate-dev libxxhash-dev pkg-config \
        zip unzip libarchive-tools cpio xz-utils bzip2 zstd brotli lz4 ncompress openssl procps \
    && rm -rf /var/lib/apt/lists/*
