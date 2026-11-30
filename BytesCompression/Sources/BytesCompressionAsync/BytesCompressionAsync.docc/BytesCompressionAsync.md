# ``BytesCompressionAsync``

Decoding compressed streams on every core: blocks decoded in parallel and delivered in order, from a file or from
another stage, with a bounded pool of buffers.

## Overview

A ``ParallelBlockDecoder`` decodes the independent blocks of a format that has them (Apple Encrypted Archive segments,
`pbz` blocks, plain slices) and hands them to a consumer in order. ``ParallelStreamSource`` finds the independent units of
a stream that wasn't made in blocks (xz's blocks from its index, Zstandard's frames, bzip2's blocks) and decodes them the
same way, falling back to one decoder in order when a stream has only one unit. Buffers come from a
``BlockBufferPool`` sized by ``BlockPoolSizing``: the work never holds more memory than the budget it was given.

## Topics

### Decoding in parallel

- ``ParallelBlockDecoder``
- ``ParallelStreamSource``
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

### Errors

- ``BlockDecodingError``
- ``BlockDecodingFailure``
