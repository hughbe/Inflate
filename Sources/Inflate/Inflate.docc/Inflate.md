# ``Inflate``

Decompress deflate, zlib and gzip data.

## Overview

``Inflate`` decompresses deflate data ([RFC 1951](https://www.rfc-editor.org/rfc/rfc1951)), and the zlib ([RFC 1950](https://www.rfc-editor.org/rfc/rfc1950)) and gzip ([RFC 1952](https://www.rfc-editor.org/rfc/rfc1952)) formats that wrap it.

```swift
let data = try Inflate.zlib(compressed, limit: 100_000_000)
```

Damaged data throws an ``InflateError`` that says what is wrong.

## Topics

### Decompressing

- ``Inflate/zlib(_:dictionary:sizeHint:limit:)``
- ``Inflate/deflate(_:dictionary:sizeHint:limit:)``
- ``Inflate/gzip(_:sizeHint:limit:)``
- ``Inflate/decompress(_:format:dictionary:sizeHint:limit:)``
- ``Inflate/Format``
- ``Inflate/Result``
- ``InflateError``

### Checksums

- ``Inflate/adler32(_:initial:)-(ContiguousBytes,_)``
- ``Inflate/crc32(_:initial:)-(ContiguousBytes,_)``
