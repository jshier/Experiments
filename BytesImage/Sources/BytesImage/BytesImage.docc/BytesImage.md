# ``BytesImage``

Image decoders in Swift, on Bytes and BytesCompression. PNG first.

## Overview

``PNGInfo`` reads what a file says of its image, and ``PNGDecoder`` decodes the pixels into your memory, in the ``PixelFormat`` you ask for. A decoder is made once and used for one image after the other: it allocates only for an image that needs larger buffers than all
before it.

```swift
let info = try PNGInfo(file)
var pixels = [UInt8](repeating: 0, count: try info.byteCount(as: .rgba8))
var decoder = PNGDecoder()
var span = pixels.mutableSpan
var bytes = span.mutableBytes
try decoder.decode(file, as: .rgba8, into: &bytes)
```

`PNGDecoder(lanes: 4)` decodes images of more than about 200 KB on up to four threads. `BytesImageAsync` has the call for tasks.

Colors aren't converted: ``PNGInfo`` has the profile, gamma, and code points for whoever shows them.

## Topics

### Decoding

- ``PNGDecoder``
- ``PixelFormat``

### What a file says

- ``PNGInfo``
- ``PNGInfo/Warnings``
