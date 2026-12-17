//
//  Decoder.swift
//  Inflate
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Decodes deflate data (RFC 1951) into a buffer allocated with `malloc`.
///
/// The decoder reads input 8 bytes at a time into a 64-bit buffer, which holds at least 56 bits after each refill:
/// enough for a literal/length code, a distance code and their extra bits (48 bits at most). Most symbols are decoded by
/// a fast loop that runs while there are at least 16 bytes of input and room for the longest match, and so doesn't check
/// either for each symbol. Near the end of the input or of the output limit, a slower loop checks everything. It
/// pretends that zero bytes follow the input, and the decoder throws `truncated` if it uses one.
///
/// The caller frees the decoder's memory with `deallocate()`, after taking the output with `takeOutput()` if it wants
/// it. The decoder is a struct, not a class, so that reading its properties doesn't check for exclusive access.
struct Decoder {
    let input: UnsafePointer<UInt8>
    let inputCount: Int
    var position: Int
    var bitBuffer: UInt64 = 0
    var bitCount = 0
    /// How many of the bytes in the bit buffer are past the end of the input.
    var overread = 0

    var output: UnsafeMutablePointer<UInt8>
    var capacity: Int
    var count: Int
    /// Where the decompressed data starts in the output: after the preset dictionary, if there is one.
    let start: Int
    let limit: Int

    let literalLengthTable: UnsafeMutablePointer<UInt32>
    let distanceTable: UnsafeMutablePointer<UInt32>
    let codeLengthTable: UnsafeMutablePointer<UInt32>
    let lengths: UnsafeMutablePointer<UInt8>

    /// Room left at the end of the output, so that a match can be copied 16 bytes at a time past its end.
    static let slack = 16

    init(input: UnsafeRawBufferPointer, dictionary: UnsafeRawBufferPointer?, sizeHint: Int?, limit: Int) throws {
        self.input = input.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? UnsafePointer(bitPattern: 1)!
        inputCount = input.count
        position = 0
        self.limit = limit

        let dictionaryCount = dictionary?.count ?? 0
        start = dictionaryCount
        count = dictionaryCount
        let estimate = sizeHint ?? input.count.multipliedReportingOverflow(by: 4).partialValue
        capacity = dictionaryCount + min(max(estimate, 256), max(limit, 0), 1 << 30) + Decoder.slack
        guard let output = malloc(capacity) else {
            throw InflateError.outOfMemory
        }
        self.output = output.assumingMemoryBound(to: UInt8.self)
        if let dictionary, let base = dictionary.baseAddress, dictionaryCount > 0 {
            memcpy(self.output, base, dictionaryCount)
        }

        let tableCount = HuffmanTable.literalLengthCapacity + HuffmanTable.distanceCapacity + HuffmanTable.codeLengthCapacity
        literalLengthTable = .allocate(capacity: tableCount)
        distanceTable = literalLengthTable + HuffmanTable.literalLengthCapacity
        codeLengthTable = distanceTable + HuffmanTable.distanceCapacity
        lengths = .allocate(capacity: 320)
    }

    var outputTaken = false

    func deallocate() {
        if !outputTaken {
            free(output)
        }
        literalLengthTable.deallocate()
        lengths.deallocate()
    }

    /// Takes the decompressed data, without any dictionary, to be freed with `free`.
    mutating func takeOutput() -> (pointer: UnsafeMutablePointer<UInt8>, count: Int) {
        let size = count - start
        if start > 0 {
            memmove(output, output + start, size)
        }
        outputTaken = true
        return (output, size)
    }

    /// How many bytes of input the decoder has used, counting the bytes of a partly used byte.
    var inputUsed: Int {
        return position - (bitCount >> 3 - overread)
    }

    // MARK: - Bits

    @inline(__always)
    mutating func refill() throws {
        if position &+ 8 <= inputCount {
            let word = UInt64(littleEndian: UnsafeRawPointer(input + position).loadUnaligned(as: UInt64.self))
            bitBuffer |= word &<< UInt64(truncatingIfNeeded: bitCount)
            position &+= (63 &- bitCount) &>> 3
            bitCount |= 56
        } else {
            try slowRefill()
        }
    }

    @inline(never)
    mutating func slowRefill() throws {
        while bitCount < 56 {
            if position < inputCount {
                bitBuffer |= UInt64(input[position]) &<< UInt64(truncatingIfNeeded: bitCount)
                position += 1
            } else {
                overread += 1
                // The bit buffer holds at most 8 bytes, so more than 8 bytes past the end means bits past the end were
                // used.
                if overread > 8 {
                    throw InflateError.truncated
                }
            }
            bitCount += 8
        }
    }

    @inline(__always)
    func peek(_ count: Int) -> Int {
        return Int(truncatingIfNeeded: bitBuffer) & ((1 &<< count) &- 1)
    }

    @inline(__always)
    mutating func consume(_ count: Int) {
        bitBuffer &>>= UInt64(truncatingIfNeeded: count)
        bitCount &-= count
    }

    @inline(__always)
    mutating func read(_ count: Int) throws -> Int {
        if bitCount < count {
            try refill()
        }
        let value = peek(count)
        consume(count)
        return value
    }

    /// Throws `truncated` if the bits used so far include any past the end of the input.
    func checkNotPastEnd() throws {
        if bitCount < overread * 8 {
            throw InflateError.truncated
        }
    }

    // MARK: - Output

    @inline(never)
    mutating func grow(toFit extra: Int) throws {
        guard extra <= limit - (count - start) else {
            throw InflateError.outputLimitExceeded
        }
        var newCapacity = max(capacity, 1024)
        while newCapacity - Decoder.slack < count + extra {
            newCapacity = newCapacity.multipliedReportingOverflow(by: 2).partialValue
        }
        if limit <= Int.max - start - Decoder.slack {
            newCapacity = min(newCapacity, start + limit + Decoder.slack)
        }
        guard let grown = realloc(output, newCapacity) else {
            throw InflateError.outOfMemory
        }
        output = grown.assumingMemoryBound(to: UInt8.self)
        capacity = newCapacity
    }

    // MARK: - Blocks

    /// Decodes blocks until the last one ends.
    mutating func decode() throws {
        while true {
            try refill()
            let isFinal = peek(1) == 1
            let type = peek(3) >> 1
            consume(3)
            switch type {
            case 0:
                try decodeStoredBlock()
            case 1:
                let tables = FixedTables.shared
                try decodeCompressedBlock(literalLength: tables.literalLength, distance: tables.distance)
            case 2:
                try readDynamicTables()
                try decodeCompressedBlock(literalLength: literalLengthTable, distance: distanceTable)
            default:
                throw InflateError.invalidBlockType
            }
            if isFinal {
                try checkNotPastEnd()
                return
            }
        }
    }

    /// Moves the input position back to the first byte not used, dropping the bits left in the current byte, so that the
    /// input can be read a byte at a time.
    mutating func alignToByte() throws {
        consume(bitCount & 7)
        let buffered = bitCount >> 3 - overread
        guard buffered >= 0 else {
            throw InflateError.truncated
        }
        position -= buffered
        bitBuffer = 0
        bitCount = 0
        overread = 0
    }

    mutating func decodeStoredBlock() throws {
        try alignToByte()
        guard inputCount - position >= 4 else {
            throw InflateError.truncated
        }
        let length = Int(input[position]) | Int(input[position + 1]) << 8
        let complement = Int(input[position + 2]) | Int(input[position + 3]) << 8
        position += 4
        guard length == complement ^ 0xFFFF else {
            throw InflateError.storedLengthMismatch
        }
        guard inputCount - position >= length else {
            throw InflateError.truncated
        }
        if count + length + Decoder.slack > capacity {
            try grow(toFit: length)
        }
        memcpy(output + count, input + position, length)
        count += length
        position += length
    }

    static let codeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    mutating func readDynamicTables() throws {
        try refill()
        let literalLengthCount = peek(5) + 257
        consume(5)
        let distanceCount = peek(5) + 1
        consume(5)
        let codeLengthCount = peek(4) + 4
        consume(4)
        // RFC 1951 allows 286 and 30 codes, though the 5-bit counts can say more.
        guard literalLengthCount <= 286, distanceCount <= 30 else {
            throw InflateError.tooManySymbols
        }

        lengths.initialize(repeating: 0, count: 19)
        for index in 0..<codeLengthCount {
            lengths[Decoder.codeLengthOrder[index]] = UInt8(try read(3))
        }
        try HuffmanTable.build(lengths: lengths, count: 19, kind: .codeLength, rootBits: HuffmanTable.codeLengthRootBits, into: codeLengthTable)

        let total = literalLengthCount + distanceCount
        var index = 0
        while index < total {
            if bitCount < 14 {
                try refill()
            }
            let entry = codeLengthTable[peek(HuffmanTable.codeLengthRootBits)]
            guard entry >> 8 & 0xFF != HuffmanTable.invalid else {
                throw InflateError.invalidCode
            }
            consume(Int(entry & 0xFF))
            let symbol = Int(entry >> 16)

            if symbol < 16 {
                lengths[index] = UInt8(symbol)
                index += 1
                continue
            }
            let value: UInt8
            let repeatCount: Int
            switch symbol {
            case 16:
                guard index > 0 else {
                    throw InflateError.invalidCodeLengths
                }
                value = lengths[index - 1]
                repeatCount = 3 + peek(2)
                consume(2)
            case 17:
                value = 0
                repeatCount = 3 + peek(3)
                consume(3)
            default:
                value = 0
                repeatCount = 11 + peek(7)
                consume(7)
            }
            guard index + repeatCount <= total else {
                throw InflateError.invalidCodeLengths
            }
            (lengths + index).initialize(repeating: value, count: repeatCount)
            index += repeatCount
        }

        guard lengths[256] > 0 else {
            throw InflateError.missingEndOfBlock
        }
        try HuffmanTable.build(lengths: lengths, count: literalLengthCount, kind: .literalLength, rootBits: HuffmanTable.literalLengthRootBits, into: literalLengthTable)
        try HuffmanTable.build(lengths: lengths + literalLengthCount, count: distanceCount, kind: .distance, rootBits: HuffmanTable.distanceRootBits, into: distanceTable)
    }

    /// Decodes a block compressed with Huffman codes.
    ///
    /// The decoder's state is copied into local variables while the block is decoded. Stored properties of `self` could
    /// be changed by any write to the output, as far as the compiler knows, so it would read them from memory again
    /// after every byte written. Local variables stay in registers.
    mutating func decodeCompressedBlock(literalLength: UnsafeMutablePointer<UInt32>, distance: UnsafeMutablePointer<UInt32>) throws {
        let literalLengthMask = (1 << HuffmanTable.literalLengthRootBits) - 1
        let distanceMask = (1 << HuffmanTable.distanceRootBits) - 1
        let input = self.input
        let inputCount = self.inputCount
        var position = self.position
        var bitBuffer = self.bitBuffer
        var bitCount = self.bitCount
        var output = self.output
        var capacity = self.capacity
        var count = self.count
        defer {
            self.position = position
            self.bitBuffer = bitBuffer
            self.bitCount = bitCount
            self.count = count
        }

        while true {
            // The fast loop decodes symbols while at least 16 bytes of input and room for the longest match are left, so
            // that it doesn't need to check either for each symbol. It refills the bit buffer before each symbol, which
            // then holds at least 56 bits: enough for a literal/length code (15 bits), a length's extra bits (5), a
            // distance code (15) and its extra bits (13).
            //
            // The next symbol's entry is looked up before the refill, which only adds bits above the ones it uses, so
            // that the lookup doesn't wait for the refill. The bits it uses are all from the input, as a refill loads 8
            // bytes and a symbol uses at most 48 bits.
            if position &+ 16 <= inputCount && count &+ (258 &+ Decoder.slack) <= capacity {
                bitBuffer |= UInt64(littleEndian: UnsafeRawPointer(input + position).loadUnaligned(as: UInt64.self)) &<< UInt64(truncatingIfNeeded: bitCount)
                position &+= (63 &- bitCount) &>> 3
                bitCount |= 56
                var entry = literalLength[Int(truncatingIfNeeded: bitBuffer) & literalLengthMask]

                while true {
                    if entry & (HuffmanTable.subtable << 8) != 0 {
                        let rootLength = entry & 0xFF
                        bitBuffer &>>= UInt64(truncatingIfNeeded: rootLength)
                        bitCount &-= Int(rootLength)
                        entry = literalLength[Int(entry &>> 16) &+ (Int(truncatingIfNeeded: bitBuffer) & ((1 &<< Int(entry &>> 8 & 0x1F)) &- 1))]
                    }
                    let kind = entry &>> 8 & 0xFF
                    let codeLength = Int(entry & 0xFF)
                    if kind == HuffmanTable.literal {
                        bitBuffer &>>= UInt64(truncatingIfNeeded: codeLength)
                        bitCount &-= codeLength
                        output[count] = UInt8(truncatingIfNeeded: entry &>> 16)
                        count &+= 1
                    } else if kind >= HuffmanTable.invalid {
                        if kind == HuffmanTable.endOfBlock {
                            bitBuffer &>>= UInt64(truncatingIfNeeded: codeLength)
                            bitCount &-= codeLength
                            return
                        }
                        throw InflateError.invalidCode
                    } else {
                        let extraBits = Int(kind)
                        let length = Int(entry &>> 16) &+ (Int(truncatingIfNeeded: bitBuffer &>> UInt64(truncatingIfNeeded: codeLength)) & ((1 &<< extraBits) &- 1))
                        bitBuffer &>>= UInt64(truncatingIfNeeded: codeLength &+ extraBits)
                        bitCount &-= codeLength &+ extraBits

                        var distanceEntry = distance[Int(truncatingIfNeeded: bitBuffer) & distanceMask]
                        if distanceEntry & (HuffmanTable.subtable << 8) != 0 {
                            let rootLength = distanceEntry & 0xFF
                            bitBuffer &>>= UInt64(truncatingIfNeeded: rootLength)
                            bitCount &-= Int(rootLength)
                            distanceEntry = distance[Int(distanceEntry &>> 16) &+ (Int(truncatingIfNeeded: bitBuffer) & ((1 &<< Int(distanceEntry &>> 8 & 0x1F)) &- 1))]
                        }
                        let distanceKind = distanceEntry &>> 8 & 0xFF
                        guard distanceKind != HuffmanTable.invalid else {
                            throw InflateError.invalidCode
                        }
                        let distanceCodeLength = Int(distanceEntry & 0xFF)
                        let distanceExtraBits = Int(distanceKind)
                        let matchDistance = Int(distanceEntry &>> 16) &+ (Int(truncatingIfNeeded: bitBuffer &>> UInt64(truncatingIfNeeded: distanceCodeLength)) & ((1 &<< distanceExtraBits) &- 1))
                        bitBuffer &>>= UInt64(truncatingIfNeeded: distanceCodeLength &+ distanceExtraBits)
                        bitCount &-= distanceCodeLength &+ distanceExtraBits
                        guard matchDistance <= count else {
                            throw InflateError.distanceTooFarBack
                        }
                        Decoder.copyMatch(to: output + count, from: output + (count &- matchDistance), length: length, distance: matchDistance)
                        count &+= length
                    }

                    entry = literalLength[Int(truncatingIfNeeded: bitBuffer) & literalLengthMask]
                    guard position &+ 16 <= inputCount && count &+ (258 &+ Decoder.slack) <= capacity else {
                        break
                    }
                    bitBuffer |= UInt64(littleEndian: UnsafeRawPointer(input + position).loadUnaligned(as: UInt64.self)) &<< UInt64(truncatingIfNeeded: bitCount)
                    position &+= (63 &- bitCount) &>> 3
                    bitCount |= 56
                }
            }

            // Make room for the fast loop if the limit allows it.
            if count &+ (258 &+ Decoder.slack) > capacity && 258 <= limit - (count - start) {
                self.count = count
                try grow(toFit: 258)
                (output, capacity) = (self.output, self.capacity)
                continue
            }

            // Near the end of the input or the output limit, one symbol is decoded with every check.

            // A literal/length code takes up to 15 bits. After a literal, the bits left are usually enough for the next
            // code, so the buffer is refilled only when they aren't.
            if bitCount < 15 {
                if position &+ 8 <= inputCount {
                    bitBuffer |= UInt64(littleEndian: UnsafeRawPointer(input + position).loadUnaligned(as: UInt64.self)) &<< UInt64(truncatingIfNeeded: bitCount)
                    position &+= (63 &- bitCount) &>> 3
                    bitCount |= 56
                } else {
                    (self.position, self.bitBuffer, self.bitCount) = (position, bitBuffer, bitCount)
                    try slowRefill()
                    (position, bitBuffer, bitCount) = (self.position, self.bitBuffer, self.bitCount)
                }
            }

            var entry = literalLength[Int(truncatingIfNeeded: bitBuffer) & literalLengthMask]
            var kind = entry &>> 8 & 0xFF
            if kind & HuffmanTable.subtable != 0 {
                let rootLength = entry & 0xFF
                bitBuffer &>>= UInt64(truncatingIfNeeded: rootLength)
                bitCount &-= Int(rootLength)
                entry = literalLength[Int(entry &>> 16) &+ (Int(truncatingIfNeeded: bitBuffer) & ((1 &<< Int(kind & 0x1F)) &- 1))]
                kind = entry &>> 8 & 0xFF
            }
            let codeLength = entry & 0xFF

            if kind == HuffmanTable.literal {
                bitBuffer &>>= UInt64(truncatingIfNeeded: codeLength)
                bitCount &-= Int(codeLength)
                if count &+ (1 &+ Decoder.slack) > capacity {
                    self.count = count
                    try grow(toFit: 1)
                    (output, capacity) = (self.output, self.capacity)
                }
                output[count] = UInt8(truncatingIfNeeded: entry &>> 16)
                count &+= 1
                continue
            }
            if kind == HuffmanTable.endOfBlock {
                bitBuffer &>>= UInt64(truncatingIfNeeded: codeLength)
                bitCount &-= Int(codeLength)
                return
            }
            if kind == HuffmanTable.invalid {
                throw InflateError.invalidCode
            }

            // A length's extra bits, a distance code and its extra bits take up to 5 + 15 + 13 bits.
            if bitCount < 33 {
                if position &+ 8 <= inputCount {
                    bitBuffer |= UInt64(littleEndian: UnsafeRawPointer(input + position).loadUnaligned(as: UInt64.self)) &<< UInt64(truncatingIfNeeded: bitCount)
                    position &+= (63 &- bitCount) &>> 3
                    bitCount |= 56
                } else {
                    (self.position, self.bitBuffer, self.bitCount) = (position, bitBuffer, bitCount)
                    try slowRefill()
                    (position, bitBuffer, bitCount) = (self.position, self.bitBuffer, self.bitCount)
                }
            }
            // The code and its extra bits are taken together.
            let extraBits = Int(kind)
            let length = Int(entry &>> 16) &+ (Int(truncatingIfNeeded: bitBuffer &>> UInt64(truncatingIfNeeded: codeLength)) & ((1 &<< extraBits) &- 1))
            bitBuffer &>>= UInt64(truncatingIfNeeded: Int(codeLength) &+ extraBits)
            bitCount &-= Int(codeLength) &+ extraBits

            var distanceEntry = distance[Int(truncatingIfNeeded: bitBuffer) & distanceMask]
            var distanceKind = distanceEntry &>> 8 & 0xFF
            if distanceKind & HuffmanTable.subtable != 0 {
                let rootLength = distanceEntry & 0xFF
                bitBuffer &>>= UInt64(truncatingIfNeeded: rootLength)
                bitCount &-= Int(rootLength)
                distanceEntry = distance[Int(distanceEntry &>> 16) &+ (Int(truncatingIfNeeded: bitBuffer) & ((1 &<< Int(distanceKind & 0x1F)) &- 1))]
                distanceKind = distanceEntry &>> 8 & 0xFF
            }
            guard distanceKind != HuffmanTable.invalid else {
                throw InflateError.invalidCode
            }
            let distanceCodeLength = Int(distanceEntry & 0xFF)
            let distanceExtraBits = Int(distanceKind)
            let matchDistance = Int(distanceEntry &>> 16) &+ (Int(truncatingIfNeeded: bitBuffer &>> UInt64(truncatingIfNeeded: distanceCodeLength)) & ((1 &<< distanceExtraBits) &- 1))
            bitBuffer &>>= UInt64(truncatingIfNeeded: distanceCodeLength &+ distanceExtraBits)
            bitCount &-= distanceCodeLength &+ distanceExtraBits

            guard matchDistance <= count else {
                throw InflateError.distanceTooFarBack
            }
            if count &+ length &+ Decoder.slack > capacity {
                self.count = count
                try grow(toFit: length)
                (output, capacity) = (self.output, self.capacity)
            }
            Decoder.copyMatch(to: output + count, from: output + (count &- matchDistance), length: length, distance: matchDistance)
            count &+= length
        }
    }

    /// Copies a match of `length` bytes, at least 3, from `distance` bytes back. The copy may write up to 15 bytes past
    /// the end of the match, which the slack at the end of the output leaves room for and later writes overwrite.
    ///
    /// Most matches are short, so the first 16 bytes are copied without checking the length.
    @inline(__always)
    static func copyMatch(to destination: UnsafeMutablePointer<UInt8>, from source: UnsafeMutablePointer<UInt8>, length: Int, distance: Int) {
        var destination = UnsafeMutableRawPointer(destination)
        var source = UnsafeRawPointer(source)
        let end = destination + length
        if distance >= 16 {
            // Each 16 bytes are read from bytes already written, as the source is at least 16 bytes behind.
            destination.storeBytes(of: source.loadUnaligned(as: SIMD16<UInt8>.self), as: SIMD16<UInt8>.self)
            while destination + 16 < end {
                destination += 16
                source += 16
                destination.storeBytes(of: source.loadUnaligned(as: SIMD16<UInt8>.self), as: SIMD16<UInt8>.self)
            }
        } else if distance >= 8 {
            destination.storeBytes(of: source.loadUnaligned(as: UInt64.self), as: UInt64.self)
            (destination + 8).storeBytes(of: (source + 8).loadUnaligned(as: UInt64.self), as: UInt64.self)
            destination += 16
            source += 16
            while destination < end {
                destination.storeBytes(of: source.loadUnaligned(as: UInt64.self), as: UInt64.self)
                destination += 8
                source += 8
            }
        } else if distance == 1 {
            memset(destination, Int32(source.load(as: UInt8.self)), length)
        } else {
            repeat {
                destination.storeBytes(of: source.load(as: UInt8.self), as: UInt8.self)
                destination += 1
                source += 1
            } while destination < end
        }
    }
}
