//
//  Inflate.swift
//  Inflate
//

import Foundation

/// Decompresses deflate data ([RFC 1951](https://www.rfc-editor.org/rfc/rfc1951)), and the zlib
/// ([RFC 1950](https://www.rfc-editor.org/rfc/rfc1950)) and gzip ([RFC 1952](https://www.rfc-editor.org/rfc/rfc1952))
/// formats that wrap it.
public enum Inflate {
    /// How the deflate data is wrapped.
    public enum Format: Sendable, Hashable {
        /// Deflate data with nothing around it, as in ZIP files.
        case deflate
        /// A 2-byte header, the deflate data, and an Adler-32 checksum of the decompressed data.
        case zlib
        /// One or more gzip members, each with a header, the deflate data, and a CRC-32 and the length of the decompressed
        /// data.
        case gzip
    }

    /// The decompressed data and how much of the input it came from.
    public struct Result: Sendable {
        /// The decompressed data.
        public var data: Data
        /// How many bytes of the input the compressed data took up, including any header and checksum. Data after this
        /// isn't part of the compressed data.
        public var inputCount: Int
    }

    /// Decompresses zlib data, such as the data in a PDF stream or a PNG image.
    ///
    /// - Parameters:
    ///   - data: The zlib data.
    ///   - dictionary: The preset dictionary, for data compressed with one. The data's header gives the dictionary's
    ///     Adler-32 checksum, and the dictionary must match it.
    ///   - sizeHint: The size of the decompressed data, if it's known, so that the output is allocated once.
    ///   - limit: The most bytes to decompress. Decompressing more throws `outputLimitExceeded`, which protects against
    ///     data made to decompress to an unreasonable size.
    public static func zlib(_ data: some ContiguousBytes, dictionary: Data? = nil, sizeHint: Int? = nil, limit: Int = .max) throws -> Data {
        return try data.withUnsafeBytes { try decompress($0, format: .zlib, dictionary: dictionary, sizeHint: sizeHint, limit: limit).data }
    }

    /// Decompresses deflate data with nothing around it, such as a file in a ZIP archive.
    public static func deflate(_ data: some ContiguousBytes, dictionary: Data? = nil, sizeHint: Int? = nil, limit: Int = .max) throws -> Data {
        return try data.withUnsafeBytes { try decompress($0, format: .deflate, dictionary: dictionary, sizeHint: sizeHint, limit: limit).data }
    }

    /// Decompresses gzip data, such as a .gz file. Data with several members, one after another, decompresses to each
    /// member's data joined together, as the gzip program does.
    public static func gzip(_ data: some ContiguousBytes, sizeHint: Int? = nil, limit: Int = .max) throws -> Data {
        return try data.withUnsafeBytes { try decompress($0, format: .gzip, sizeHint: sizeHint, limit: limit).data }
    }

    /// Decompresses data in a format, and says how much of the input it took up.
    ///
    /// Bytes after the compressed data are left alone, so this can read compressed data that's followed by other data.
    /// For gzip, decompression stops at the first byte after a member that doesn't start another member.
    public static func decompress(_ input: UnsafeRawBufferPointer, format: Format, dictionary: Data? = nil, sizeHint: Int? = nil, limit: Int = .max) throws -> Result {
        switch format {
        case .deflate:
            return try inflate(input, dictionary: dictionary, sizeHint: sizeHint, limit: limit) { _ in }
        case .zlib:
            return try zlib(input, dictionary: dictionary, sizeHint: sizeHint, limit: limit)
        case .gzip:
            return try gzip(input, sizeHint: sizeHint, limit: limit)
        }
    }

    // MARK: - Formats

    private static func inflate(_ input: UnsafeRawBufferPointer, dictionary: Data?, sizeHint: Int?, limit: Int,
                                check: (UnsafeRawBufferPointer) throws -> Void) throws -> Result {
        return try withOptionalBytes(dictionary) { dictionary in
            var decoder = try Decoder(input: input, dictionary: dictionary, sizeHint: sizeHint, limit: limit)
            defer {
                decoder.deallocate()
            }
            try decoder.decode()
            let output = decoder.takeOutput()
            let inputCount = decoder.inputUsed
            let data: Data
            if output.count == 0 {
                free(output.pointer)
                data = Data()
            } else {
                data = Data(bytesNoCopy: output.pointer, count: output.count, deallocator: .free)
            }
            try data.withUnsafeBytes(check)
            return Result(data: data, inputCount: inputCount)
        }
    }

    private static func zlib(_ input: UnsafeRawBufferPointer, dictionary: Data?, sizeHint: Int?, limit: Int) throws -> Result {
        guard input.count >= 2 else {
            throw InflateError.truncated
        }
        let methodAndInfo = input[0]
        let flags = input[1]
        guard methodAndInfo & 0x0F == 8, methodAndInfo >> 4 <= 7, (UInt16(methodAndInfo) << 8 | UInt16(flags)) % 31 == 0 else {
            throw InflateError.invalidHeader
        }
        var headerCount = 2
        if flags & 0x20 != 0 {
            guard input.count >= 6 else {
                throw InflateError.truncated
            }
            let id = UInt32(input[2]) << 24 | UInt32(input[3]) << 16 | UInt32(input[4]) << 8 | UInt32(input[5])
            guard let dictionary else {
                throw InflateError.needsDictionary(id: id)
            }
            guard Inflate.adler32(dictionary) == id else {
                throw InflateError.wrongDictionary
            }
            headerCount = 6
        }

        var result = try inflate(UnsafeRawBufferPointer(rebasing: input[headerCount...]),
                                 dictionary: flags & 0x20 != 0 ? dictionary : nil, sizeHint: sizeHint, limit: limit) { _ in }
        let trailer = headerCount + result.inputCount
        guard input.count - trailer >= 4 else {
            throw InflateError.truncated
        }
        let expected = UInt32(input[trailer]) << 24 | UInt32(input[trailer + 1]) << 16 | UInt32(input[trailer + 2]) << 8 | UInt32(input[trailer + 3])
        guard Inflate.adler32(result.data) == expected else {
            throw InflateError.checksumMismatch
        }
        result.inputCount = trailer + 4
        return result
    }

    private static func gzip(_ input: UnsafeRawBufferPointer, sizeHint: Int?, limit: Int) throws -> Result {
        var data = Data()
        var position = 0
        repeat {
            let member = UnsafeRawBufferPointer(rebasing: input[position...])
            let headerCount = try gzipHeaderCount(member)
            let result = try inflate(UnsafeRawBufferPointer(rebasing: member[headerCount...]), dictionary: nil,
                                     sizeHint: data.isEmpty ? sizeHint : nil, limit: limit - data.count) { _ in }
            let trailer = headerCount + result.inputCount
            guard member.count - trailer >= 8 else {
                throw InflateError.truncated
            }
            let crc = member.loadLittleEndianUInt32(at: trailer)
            let size = member.loadLittleEndianUInt32(at: trailer + 4)
            guard Inflate.crc32(result.data) == crc else {
                throw InflateError.checksumMismatch
            }
            guard UInt32(truncatingIfNeeded: result.data.count) == size else {
                throw InflateError.lengthMismatch
            }
            if data.isEmpty {
                data = result.data
            } else {
                data.append(result.data)
            }
            position += trailer + 8
        } while input.count - position >= 2 && input[position] == 0x1F && input[position + 1] == 0x8B
        return Result(data: data, inputCount: position)
    }

    /// The size of a gzip member's header (RFC 1952 section 2.3).
    private static func gzipHeaderCount(_ input: UnsafeRawBufferPointer) throws -> Int {
        guard input.count >= 10 else {
            throw InflateError.truncated
        }
        let flags = input[3]
        guard input[0] == 0x1F, input[1] == 0x8B, input[2] == 8, flags & 0xE0 == 0 else {
            throw InflateError.invalidHeader
        }
        var position = 10
        if flags & 0x04 != 0 {
            guard input.count - position >= 2 else {
                throw InflateError.truncated
            }
            position += 2 + (Int(input[position]) | Int(input[position + 1]) << 8)
        }
        for flag in [UInt8(0x08), 0x10] where flags & flag != 0 {
            // A file name or a comment, ending with a zero byte.
            while position < input.count && input[position] != 0 {
                position += 1
            }
            position += 1
        }
        if flags & 0x02 != 0 {
            position += 2
        }
        guard position <= input.count else {
            throw InflateError.truncated
        }
        return position
    }

    private static func withOptionalBytes<R>(_ data: Data?, _ body: (UnsafeRawBufferPointer?) throws -> R) rethrows -> R {
        guard let data else {
            return try body(nil)
        }
        return try data.withUnsafeBytes { try body($0) }
    }
}

/// Why data couldn't be decompressed.
public enum InflateError: Error, Sendable, Hashable {
    /// The data ends before the compressed data does.
    case truncated
    /// A block's type is 3, which deflate doesn't use.
    case invalidBlockType
    /// A stored block's length doesn't match the complement that follows it.
    case storedLengthMismatch
    /// The code lengths of a block describe more codes than fit, or too few to be a complete code.
    case invalidCodeLengths
    /// A block says it has more than 286 literal/length codes or more than 30 distance codes.
    case tooManySymbols
    /// A block's codes have no code for the end of the block.
    case missingEndOfBlock
    /// The data has a code that isn't in the block's codes, or that stands for a symbol deflate doesn't use.
    case invalidCode
    /// A match refers to data before the start of the output.
    case distanceTooFarBack
    /// The zlib or gzip header isn't valid, or uses a compression method other than deflate.
    case invalidHeader
    /// The zlib data was compressed with a preset dictionary, which wasn't given. The ID is the dictionary's Adler-32
    /// checksum.
    case needsDictionary(id: UInt32)
    /// The preset dictionary given isn't the one the data was compressed with.
    case wrongDictionary
    /// The checksum after the compressed data doesn't match the decompressed data.
    case checksumMismatch
    /// The length after gzip data doesn't match the length of the decompressed data.
    case lengthMismatch
    /// The data decompresses to more than the limit given.
    case outputLimitExceeded
    /// Memory for the output couldn't be allocated.
    case outOfMemory
}

extension UnsafeRawBufferPointer {
    func loadLittleEndianUInt32(at offset: Int) -> UInt32 {
        return UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }
}
