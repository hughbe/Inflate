//
//  Checksums.swift
//  Inflate
//

import Foundation

extension Inflate {
    /// The Adler-32 checksum of data (RFC 1950 section 8.2), which zlib data ends with.
    ///
    /// Pass the checksum so far as `initial` to continue it over more data.
    public static func adler32(_ data: some ContiguousBytes, initial: UInt32 = 1) -> UInt32 {
        return data.withUnsafeBytes { adler32($0, initial: initial) }
    }

    public static func adler32(_ bytes: UnsafeRawBufferPointer, initial: UInt32 = 1) -> UInt32 {
        var a = UInt64(initial & 0xFFFF)
        var b = UInt64(initial >> 16)
        guard var pointer = bytes.baseAddress else {
            return initial
        }
        var remaining = bytes.count

        // Blocks of 16 bytes are added with vectors. For K blocks of bytes x(k, i):
        //
        //   a = a + sum of x(k, i)
        //   b = b + 16K × a + 16 × (sum over blocks of the bytes in the blocks before it) + sum of (16 − i) × x(k, i)
        //
        // The lanes of sums hold each lane's total and running total of block totals. 5552 bytes is the most that can be
        // added before a 32-bit lane of the running total may overflow, so the sums are reduced every 5536 bytes.
        while remaining >= 16 {
            let blocks = min(remaining, 5536) / 16
            var sums = SIMD16<UInt32>(repeating: 0)
            var runningSums = SIMD16<UInt32>(repeating: 0)
            for _ in 0..<blocks {
                runningSums &+= sums
                sums &+= SIMD16<UInt32>(truncatingIfNeeded: pointer.loadUnaligned(as: SIMD16<UInt8>.self))
                pointer += 16
            }
            let weights = SIMD16<UInt32>(16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1)
            b += UInt64(blocks * 16) * a + 16 * UInt64(runningSums.wrappedSum()) + UInt64((sums &* weights).wrappedSum())
            a += UInt64(sums.wrappedSum())
            a %= 65521
            b %= 65521
            remaining -= blocks * 16
        }
        var bytePointer = pointer.assumingMemoryBound(to: UInt8.self)
        while remaining > 0 {
            a += UInt64(bytePointer[0])
            b += a
            bytePointer += 1
            remaining -= 1
        }
        return UInt32(b % 65521) << 16 | UInt32(a % 65521)
    }

    /// The CRC-32 of data (RFC 1952 section 8), which gzip data ends with, and which ZIP files use.
    ///
    /// Pass the CRC so far as `initial` to continue it over more data.
    public static func crc32(_ data: some ContiguousBytes, initial: UInt32 = 0) -> UInt32 {
        return data.withUnsafeBytes { crc32($0, initial: initial) }
    }

    public static func crc32(_ bytes: UnsafeRawBufferPointer, initial: UInt32 = 0) -> UInt32 {
        guard var pointer = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            return initial
        }
        var crc = ~initial
        var remaining = bytes.count
        CRC32Table.shared.table.withUnsafeBufferPointer { table in
            let t = table.baseAddress!
            // Slicing by 8: each step reads 8 bytes and looks each one up in its own table.
            while remaining >= 8 {
                let word = UInt64(littleEndian: UnsafeRawPointer(pointer).loadUnaligned(as: UInt64.self))
                let low = UInt32(truncatingIfNeeded: word) ^ crc
                let high = UInt32(truncatingIfNeeded: word >> 32)
                crc = t[7 * 256 + Int(low & 0xFF)] ^ t[6 * 256 + Int(low >> 8 & 0xFF)]
                    ^ t[5 * 256 + Int(low >> 16 & 0xFF)] ^ t[4 * 256 + Int(low >> 24)]
                    ^ t[3 * 256 + Int(high & 0xFF)] ^ t[2 * 256 + Int(high >> 8 & 0xFF)]
                    ^ t[1 * 256 + Int(high >> 16 & 0xFF)] ^ t[Int(high >> 24)]
                pointer += 8
                remaining -= 8
            }
            while remaining > 0 {
                crc = t[Int((crc ^ UInt32(pointer[0])) & 0xFF)] ^ crc >> 8
                pointer += 1
                remaining -= 1
            }
        }
        return ~crc
    }
}

/// Eight tables of 256 entries for the CRC-32 with the polynomial 0xEDB88320, built once.
final class CRC32Table: Sendable {
    static let shared = CRC32Table()

    let table: [UInt32]

    private init() {
        var table = [UInt32](repeating: 0, count: 8 * 256)
        for index in 0..<256 {
            var crc = UInt32(index)
            for _ in 0..<8 {
                crc = crc & 1 != 0 ? 0xEDB88320 ^ crc >> 1 : crc >> 1
            }
            table[index] = crc
        }
        for index in 0..<256 {
            for slice in 1..<8 {
                let previous = table[(slice - 1) * 256 + index]
                table[slice * 256 + index] = table[Int(previous & 0xFF)] ^ previous >> 8
            }
        }
        self.table = table
    }
}
