//
//  HuffmanTable.swift
//  Inflate
//

/// Decoding tables for the Huffman codes of a deflate block (RFC 1951 section 3.2.2).
///
/// A table is indexed by the next `rootBits` bits of input, least significant bit first, as deflate packs codes. Each
/// entry is a `UInt32`:
///
/// - bits 0–7: how many bits of input the entry's code takes up;
/// - bits 8–15: what the entry is (see the constants below);
/// - bits 16–31: the entry's value, such as the literal byte, the base of a length or distance, or where a subtable starts.
///
/// Codes longer than `rootBits` are in subtables. The root entry for their first `rootBits` bits points to a subtable
/// indexed by the next bits. Input that isn't a code, which only an incomplete code has, has an `invalid` entry that
/// takes up one bit, so that the decoder needs to check the kind only.
enum HuffmanTable {
    /// A literal byte, or a code length symbol in the code length table.
    static let literal: UInt32 = 0x40
    /// The end of the block.
    static let endOfBlock: UInt32 = 0x60
    /// A symbol that deflate doesn't use: literal/length symbols 286 and 287 and distance symbols 30 and 31, which have
    /// codes in the fixed codes and can have codes in a block's own codes.
    static let invalid: UInt32 = 0x20
    /// A subtable, whose size in bits is in the low bits of the kind.
    static let subtable: UInt32 = 0x80
    // A kind below 0x20 is a length or a distance, and is the number of extra bits that follow its code.

    /// The entry for input that isn't a code.
    static let notACode: UInt32 = invalid << 8 | 1

    static let literalLengthRootBits = 10
    static let distanceRootBits = 8
    static let codeLengthRootBits = 7

    /// The most entries a literal/length table can need: the root, and 288 symbols each with a subtable of up to 5 bits.
    static let literalLengthCapacity = (1 << literalLengthRootBits) + 288 * (1 << (15 - literalLengthRootBits))
    /// The most entries a distance table can need: the root, and 32 symbols each with a subtable of up to 7 bits.
    static let distanceCapacity = (1 << distanceRootBits) + 32 * (1 << (15 - distanceRootBits))
    static let codeLengthCapacity = 1 << codeLengthRootBits

    enum Kind {
        case literalLength
        case distance
        case codeLength
    }

    static let lengthBase: [UInt16] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    static let lengthExtra: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    static let distanceBase: [UInt16] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
    static let distanceExtra: [UInt8] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]

    /// The entry for a symbol, without its length.
    @inline(__always)
    static func entry(for symbol: Int, kind: Kind) -> UInt32 {
        switch kind {
        case .literalLength:
            if symbol < 256 {
                return UInt32(symbol) << 16 | literal << 8
            } else if symbol == 256 {
                return endOfBlock << 8
            } else if symbol < 286 {
                return UInt32(lengthBase[symbol - 257]) << 16 | UInt32(lengthExtra[symbol - 257]) << 8
            }
            return invalid << 8
        case .distance:
            if symbol < 30 {
                return UInt32(distanceBase[symbol]) << 16 | UInt32(distanceExtra[symbol]) << 8
            }
            return invalid << 8
        case .codeLength:
            return UInt32(symbol) << 16 | literal << 8
        }
    }

    /// Builds the table for a code given by the code length of each symbol, as deflate gives them.
    ///
    /// Throws if the lengths describe more codes than fit (an over-subscribed code), or fewer, unless the code is a single
    /// code of one bit or has no codes at all, which deflate allows for a distance code. zlib accepts the same codes.
    static func build(lengths: UnsafePointer<UInt8>, count: Int, kind: Kind, rootBits: Int, into table: UnsafeMutablePointer<UInt32>) throws {
        try withUnsafeTemporaryAllocation(of: Int.self, capacity: 32) { counts in
            counts.initialize(repeating: 0)
            var maxLength = 0
            for symbol in 0..<count {
                let length = Int(lengths[symbol])
                counts[length] += 1
                maxLength = max(maxLength, length)
            }

            let rootSize = 1 << rootBits
            table.initialize(repeating: notACode, count: rootSize)
            if maxLength == 0 {
                return
            }

            var left = 1
            for length in 1...15 {
                left <<= 1
                left -= counts[length]
                if left < 0 {
                    throw InflateError.invalidCodeLengths
                }
            }
            if left > 0 && (kind == .codeLength || maxLength != 1) {
                throw InflateError.invalidCodeLengths
            }

            // The first code of each length, in canonical order (RFC 1951 section 3.2.2), kept in counts[16...31].
            var code = 0
            counts[0] = 0
            for length in 1...15 {
                code = (code + counts[length - 1]) << 1
                counts[16 + length] = code
            }

            // Each root entry whose codes are longer than the root gets a subtable as large as its longest code needs.
            var nextSubtable = rootSize
            if maxLength > rootBits {
                try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: rootSize) { subtableBits in
                    subtableBits.initialize(repeating: 0)
                    var nextCode = Array(UnsafeBufferPointer(start: counts.baseAddress! + 16, count: 16))
                    for symbol in 0..<count {
                        let length = Int(lengths[symbol])
                        guard length > 0 else {
                            continue
                        }
                        let reversed = reverse(nextCode[length], bits: length)
                        nextCode[length] += 1
                        if length > rootBits {
                            let prefix = reversed & (rootSize - 1)
                            subtableBits[prefix] = max(subtableBits[prefix], UInt8(length - rootBits))
                        }
                    }
                    for prefix in 0..<rootSize where subtableBits[prefix] > 0 {
                        let bits = Int(subtableBits[prefix])
                        table[prefix] = UInt32(nextSubtable) << 16 | (subtable | UInt32(bits)) << 8 | UInt32(rootBits)
                        (table + nextSubtable).initialize(repeating: notACode, count: 1 << bits)
                        nextSubtable += 1 << bits
                    }
                    if nextSubtable > capacity(kind) {
                        throw InflateError.invalidCodeLengths
                    }
                }
            }

            for symbol in 0..<count {
                let length = Int(lengths[symbol])
                guard length > 0 else {
                    continue
                }
                let reversed = reverse(counts[16 + length], bits: length)
                counts[16 + length] += 1
                let value = entry(for: symbol, kind: kind)

                if length <= rootBits {
                    let entry = value | UInt32(length)
                    var index = reversed
                    while index < rootSize {
                        table[index] = entry
                        index += 1 << length
                    }
                } else {
                    let root = table[reversed & (rootSize - 1)]
                    let start = Int(root >> 16)
                    let bits = Int(root >> 8 & 0x1F)
                    let entry = value | UInt32(length - rootBits)
                    var index = reversed >> rootBits
                    while index < 1 << bits {
                        table[start + index] = entry
                        index += 1 << (length - rootBits)
                    }
                }
            }
        }
    }

    static func capacity(_ kind: Kind) -> Int {
        switch kind {
        case .literalLength:
            return literalLengthCapacity
        case .distance:
            return distanceCapacity
        case .codeLength:
            return codeLengthCapacity
        }
    }

    @inline(__always)
    static func reverse(_ code: Int, bits: Int) -> Int {
        var code = code
        var result = 0
        for _ in 0..<bits {
            result = result << 1 | code & 1
            code >>= 1
        }
        return result
    }
}

/// The tables for blocks compressed with the fixed codes (RFC 1951 section 3.2.6), built once.
final class FixedTables: @unchecked Sendable {
    static let shared = FixedTables()

    let literalLength: UnsafeMutablePointer<UInt32>
    let distance: UnsafeMutablePointer<UInt32>

    private init() {
        literalLength = .allocate(capacity: HuffmanTable.literalLengthCapacity)
        distance = .allocate(capacity: HuffmanTable.distanceCapacity)

        var lengths = [UInt8](repeating: 8, count: 288)
        for symbol in 144..<256 {
            lengths[symbol] = 9
        }
        for symbol in 256..<280 {
            lengths[symbol] = 7
        }
        let distances = [UInt8](repeating: 5, count: 32)
        // The fixed codes are complete, so building them can't fail.
        try! HuffmanTable.build(lengths: lengths, count: 288, kind: .literalLength, rootBits: HuffmanTable.literalLengthRootBits, into: literalLength)
        try! HuffmanTable.build(lengths: distances, count: 32, kind: .distance, rootBits: HuffmanTable.distanceRootBits, into: distance)
    }
}
