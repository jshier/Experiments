# ``BytesCompressionAsync``

Decoding compressed streams on every core: blocks decoded in parallel and delivered in order, from a file or from
another stage, with a bounded pool of buffers.

## Overview

A ``ParallelBlockDecoder`` decodes the independent blocks of a format that has them (Apple Encrypted Archive segments,
`pbz` blocks, plain slices) and hands them to a consumer in order. ``ParallelStreamSource`` finds the independent units of
a stream that wasn't made in blocks (xz's blocks from its index, Zstandard's frames, bzip2's blocks) and decodes them the
same way, falling back to one decoder in order when a stream has only one unit. A DEFLATE stream (gzip, zlib, or raw) has no such units; a
large one is decoded by several tasks all the same, by ``ParallelInflateSource``. ``UnorderedStreamSource`` hands out xz's blocks (and
lzip's members) in pieces as they're decoded, in no order, for a file that takes them so. Buffers come from a
``BlockBufferPool`` sized by ``BlockPoolSizing``: the work never holds more memory than the budget it was given.

## Topics

### Decoding in parallel

- ``ParallelBlockDecoder``
- ``ParallelStreamSource``
- ``ParallelInflateSource``
- ``UnorderedStreamSource``
- ``StreamPiece``
- ``StreamBlockSource``
- ``UpstreamBlocks``

### Blocks and buffers

- ``DecodedBlock``
- ``BlockKind``
- ``BlockBufferPool``
- ``BlockPoolSizing``
- ``BlockJob``
- ``BlockContext``
- ``BlockDecodingCounters``

### Stages and sources

- ``OrderedBlockSource``
- ``StreamingBlockSource``
- ``BlockStage``
- ``IndexedBlockStage``
- ``BlockReadingStage``
- ``MappedBlockStage``

### Errors

- ``BlockDecodingError``
- ``BlockDecodingFailure``
