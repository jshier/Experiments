# ``BytesImage``

Image decoders and encoders in Swift, on Bytes and BytesCompression. PNG first.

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

Colors stay the file's own, unless you name a ``ColorSpace``, and pixels stay where they are stored, unless you name an ``Orientation``:

```swift
let orientation = info.orientation(of: file)
try decoder.decode(file, as: .premultipliedBGRA8, in: .displayP3, orientation: orientation, into: &bytes)
```

``PNGEncoder`` goes the other way, from pixels in a ``PixelLayout`` to a file, from fast (``PNGEncoder/Compression/fastest``) to small (``PNGEncoder/Compression/level(_:)``), on one thread or several:

```swift
var encoder = PNGEncoder(.fast)
var file = ByteBuffer(capacity: 1 << 20)
try encoder.encode(pixels, width: 640, height: 480, as: .premultipliedBGRA8, in: .displayP3, appendingTo: &file)
```

## Topics

### Decoding

- ``PNGDecoder``
- ``PixelFormat``

### Encoding

- ``PNGEncoder``
- ``PixelLayout``

### What a file says

- ``PNGInfo``
- ``PNGInfo/Warnings``
- ``PNGInfo/colorSpace(of:)``
- ``PNGInfo/orientation(of:)``

### Colors

- ``ColorSpace``
- ``ICCProfile``
- ``PNGColorChunk``

### Turning

- ``Orientation``
