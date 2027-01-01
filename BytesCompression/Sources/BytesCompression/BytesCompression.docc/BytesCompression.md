# ``BytesCompression``

Compression codecs in Swift on Bytes' readers and writers: DEFLATE, zlib, and gzip; Brotli; Zstandard; LZMA, LZMA2,
xz, and lzip; bzip2; LZ4; and Apple's LZFSE, LZVN, LZBITMAP, and LZRAVEN, with the containers that name them.

## Overview

Most code needs two types. ``Compressor`` encodes and ``Decompressor`` decodes any format named by a
``CompressionFormat`` or ``DecompressionFormat``, one-shot or streaming, reused across streams without allocating again.
``DecompressionFormat`` can also be detected from a stream's first bytes. ``ChunkedDecompressor`` decodes a stream that
arrives in pieces into output you hand it in pieces.

The per-format coders (``DeflateEncoder``, ``BrotliDecoder``, ``ZstdEncoder``, …) are what those two use, for code that
needs a format's own settings. Decoders bound their output and memory by what the input can expand to; encoders allocate
when made and not again.

## Topics

### Choosing a codec

- ``Compressor``
- ``Decompressor``
- ``CompressionFormat``
- ``DecompressionFormat``
- ``ChunkedDecompressor``
- ``FrameHeaders``

### DEFLATE, zlib, and gzip

- ``DeflateFormat``
- ``DeflateEncoder``
- ``DeflateDecoder``
- ``DeflateMessageEncoder``
- ``DeflateMessageDecoder``
- ``ParallelDeflateEncoder``
- ``DeflatePieceEncoder``
- ``DeflateBlockCode``
- ``ParallelDeflateDecoder``
- ``ParallelInflater``
- ``GzipHeader``

### Brotli and Zstandard

- ``BrotliEncoder``
- ``BrotliDecoder``
- ``ZstdEncoder``
- ``ZstdDecoder``

### LZ4

- ``LZ4Encoder``
- ``LZ4Decoder``

### LZMA and Apple's containers

- ``LZMAProperties``
- ``AppleArchiveCompression``
- ``PBZ``
- ``PBZError``

### RAR

- ``RAR5Decoder``
- ``RAR5Parameters``
- ``RAR4Decoder``
- ``RAR4Parameters``
- ``RAR4Decoder/ppmdMemory(firstPackedBytes:)``

### PPMd

- ``PPMd7zDecoder``
- ``PPMd7zParameters``
- ``PPMdZipDecoder``
- ``PPMdZipParameters``

### LHA

- ``LHACoding``
- ``LHADecoder``
- ``LZHUFDecoder``
- ``LArcDecoder``

### ZIP's old methods

- ``PKZIPCoding``
- ``PKZIPDecoder``

### Cabinets

- ``CabinetDecoder``
- ``CabinetMethod``

### StuffIt

- ``StuffItCoding``
- ``StuffIt13Decoder``
- ``StuffItArsenicDecoder``
- ``StuffItBrimstoneDecoder``
- ``StuffItCyanideDecoder``
- ``StuffItDarkhorseDecoder``
- ``StuffItFixedHuffmanDecoder``
- ``StuffItIronDecoder``
- ``StuffItHuffmanDecoder``
- ``LZHUFDecoder``
- ``StuffItMWDecoder``

### Compact Pro

- ``CompactProDecoder``
