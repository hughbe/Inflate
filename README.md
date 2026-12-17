# Inflate

A Swift decompressor for deflate data ([RFC 1951](https://www.rfc-editor.org/rfc/rfc1951)) and the two formats that wrap it, zlib ([RFC 1950](https://www.rfc-editor.org/rfc/rfc1950)) and gzip ([RFC 1952](https://www.rfc-editor.org/rfc/rfc1952)). Deflate is the compression in ZIP files, PNG images, PDF streams, .gz files and HTTP responses.

It is written in Swift with no dependencies apart from Foundation, and builds on Apple platforms and Linux.

## Installation

```swift
.package(url: "https://github.com/hughbe/Inflate", from: "1.0.0")
```

## Usage

```swift
import Inflate

let data = try Inflate.zlib(compressed)      // zlib data, such as a PDF stream
let file = try Inflate.deflate(entry)        // deflate data with nothing around it, such as a file in a ZIP archive
let text = try Inflate.gzip(contentsOfGzFile)
```

Each takes `Data`, `[UInt8]` or anything else that is `ContiguousBytes`, and has these options:

- `sizeHint`: the size of the decompressed data, if you know it, so that the output is allocated once.
- `limit`: the most bytes to decompress. Data that decompresses to more throws `InflateError.outputLimitExceeded`. Use it for data from untrusted sources, which can be made to decompress to many gigabytes.
- `dictionary`: the preset dictionary for zlib or deflate data compressed with one. zlib data compressed with a dictionary throws `needsDictionary(id:)` without one, where the ID is the dictionary's Adler-32 checksum.

`Inflate.decompress(_:format:)` also says how many bytes of the input the compressed data took up, for compressed data followed by other data:

```swift
let result = try bytes.withUnsafeBytes { try Inflate.decompress($0, format: .deflate) }
result.data
result.inputCount
```

gzip data with several members one after another decompresses to the members' data joined together, as the gzip program does.

`Inflate.adler32(_:)` and `Inflate.crc32(_:)` give the checksums that zlib and gzip use. Both take an `initial` checksum, to continue a checksum over more data.

## Damaged data

Damaged data throws an `InflateError` that says what is wrong, such as `truncated`, `invalidCode`, `distanceTooFarBack` or `checksumMismatch`. It never crashes or reads outside the input. The tests decompress thousands of damaged streams, and run under the address sanitizer.

The decoder accepts the same data that zlib accepts. It rejects incomplete and over-subscribed Huffman codes, apart from the single one-bit code that deflate allows, and the symbols that deflate doesn't use (literal/length codes 286 and 287, and distance codes 30 and 31).

## Speed

The decoder reads input 8 bytes at a time, decodes Huffman codes with lookup tables, and copies matches 16 bytes at a time. Most symbols are decoded in a loop that doesn't check the input or output bounds for each symbol, because it runs only while there is enough input and room for the longest match. The Adler-32 checksum is computed with vector instructions.

On an Apple M4, compared with the system's zlib 1.2.12 and with Apple's Compression framework (which doesn't check the zlib checksum), in a release build:

| Data | Size | Inflate's speed compared with zlib | Inflate's speed compared with the Compression framework |
|---|---|---|---|
| C headers and a word list | 26.9 MB | 0.87 to 0.96 times | 1.26 to 1.46 times |
| A Mach-O executable | 60 MB | 0.88 to 0.91 times | 1.27 to 1.32 times |

To measure it on your machine, put .zz files in a folder and run:

```sh
INFLATE_BENCHMARK=/path/to/folder swift test -c release --filter BenchmarkTests
```

## What it doesn't do

- It doesn't compress.
- It decompresses all of its input at once, so the input and the output must fit in memory. It doesn't decompress a stream piece by piece.
