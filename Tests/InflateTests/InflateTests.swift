import Foundation
import XCTest
@testable import Inflate

final class InflateTests: XCTestCase {
    struct Case: Decodable {
        var file: String
        var input: String
        var format: String
        var dictionary: Bool
    }

    static let resources = Bundle.module.url(forResource: "Resources", withExtension: nil)!

    static func cases() throws -> [Case] {
        let data = try Data(contentsOf: resources.appendingPathComponent("cases.json"))
        return try JSONDecoder().decode([Case].self, from: data)
    }

    func testDecompressesWhatZlibCompressed() throws {
        let cases = try Self.cases()
        XCTAssertEqual(cases.count, 49)
        var inputs: [String: Data] = [:]
        for testCase in cases {
            let compressed = try Data(contentsOf: Self.resources.appendingPathComponent(testCase.file))
            let expected = inputs[testCase.input] ?? TestInputs.input(named: testCase.input)
            inputs[testCase.input] = expected
            let dictionary = testCase.dictionary ? TestInputs.dictionary : nil

            let format: Inflate.Format
            switch testCase.format {
            case "zlib":
                format = .zlib
                XCTAssertEqual(try Inflate.zlib(compressed, dictionary: dictionary), expected, testCase.file)
            case "deflate":
                format = .deflate
                XCTAssertEqual(try Inflate.deflate(compressed, dictionary: dictionary), expected, testCase.file)
            default:
                format = .gzip
                XCTAssertEqual(try Inflate.gzip(compressed), expected, testCase.file)
            }

            // The input count is the whole file, and data after it is left alone.
            let followed = compressed + Data([0x00, 0x01, 0x02])
            let result = try followed.withUnsafeBytes { try Inflate.decompress($0, format: format, dictionary: dictionary) }
            XCTAssertEqual(result.data, expected, testCase.file)
            XCTAssertEqual(result.inputCount, compressed.count, testCase.file)

            // The size hint changes how the output is allocated but not what it is.
            XCTAssertEqual(try compressed.withUnsafeBytes { try Inflate.decompress($0, format: format, dictionary: dictionary, sizeHint: expected.count).data }, expected, testCase.file)
            XCTAssertEqual(try compressed.withUnsafeBytes { try Inflate.decompress($0, format: format, dictionary: dictionary, sizeHint: 1).data }, expected, testCase.file)

            // Every truncation throws. (A third of the way through is never between the two members of the gzip file that
            // has two, where the data that's left is a whole member.)
            for count in [0, 1, compressed.count / 3, compressed.count - 1] where count < compressed.count {
                XCTAssertThrowsError(try compressed.prefix(count).withUnsafeBytes { try Inflate.decompress($0, format: format, dictionary: dictionary) }, "\(testCase.file) truncated to \(count)")
            }
        }
    }

    func testLimitsTheOutput() throws {
        let compressed = try Data(contentsOf: Self.resources.appendingPathComponent("repeats-level9.zz"))
        XCTAssertEqual(try Inflate.zlib(compressed, limit: 120_000).count, 120_000)
        XCTAssertThrowsError(try Inflate.zlib(compressed, limit: 119_999)) { error in
            XCTAssertEqual(error as? InflateError, .outputLimitExceeded)
        }
        XCTAssertThrowsError(try Inflate.zlib(compressed, limit: 0))
    }

    func testAsksForTheDictionary() throws {
        let compressed = try Data(contentsOf: Self.resources.appendingPathComponent("text-dictionary.zz"))
        XCTAssertThrowsError(try Inflate.zlib(compressed)) { error in
            XCTAssertEqual(error as? InflateError, .needsDictionary(id: Inflate.adler32(TestInputs.dictionary)))
        }
        XCTAssertThrowsError(try Inflate.zlib(compressed, dictionary: Data("wrong".utf8))) { error in
            XCTAssertEqual(error as? InflateError, .wrongDictionary)
        }
    }

    func testRejectsInvalidData() {
        func error(_ bytes: [UInt8], _ format: Inflate.Format = .deflate) -> InflateError? {
            do {
                _ = try bytes.withUnsafeBytes { try Inflate.decompress($0, format: format) }
                return nil
            } catch {
                return error as? InflateError
            }
        }

        // Block type 3.
        XCTAssertEqual(error([0x07]), .invalidBlockType)
        // A stored block whose length's complement is wrong.
        XCTAssertEqual(error([0x01, 0x01, 0x00, 0xFF, 0xFF, 0x41]), .storedLengthMismatch)
        // A stored block shorter than its length.
        XCTAssertEqual(error([0x01, 0x05, 0x00, 0xFA, 0xFF, 0x41]), .truncated)
        // A fixed block with a match at distance 1 before any output: symbol 257 (0000001), distance code 0 (00000).
        XCTAssertEqual(error([0x03, 0x02, 0x00]), .distanceTooFarBack)
        // A fixed block with literal/length symbol 286 (11000110).
        XCTAssertEqual(error([0x1B, 0x03]), .invalidCode)
        // A fixed block with distance symbol 30 (11110) after symbol 257.
        XCTAssertEqual(error([0x03, 0x3E, 0x00]), .invalidCode)
        // A dynamic block that says it has 287 literal/length codes.
        XCTAssertEqual(error([0xF5, 0x07, 0x00]), .tooManySymbols)
        // Data that stops before the end of the last block.
        XCTAssertEqual(error([0x02]), .truncated)
        XCTAssertEqual(error([]), .truncated)
        // zlib headers with another method, a window over 32K, or a check that isn't a multiple of 31.
        XCTAssertEqual(error([0x77, 0x01], .zlib), .invalidHeader)
        XCTAssertEqual(error([0x88, 0x1C], .zlib), .invalidHeader)
        XCTAssertEqual(error([0x78, 0x9D], .zlib), .invalidHeader)
        // A zlib stream whose checksum is wrong.
        XCTAssertEqual(error([0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x02], .zlib), .checksumMismatch)
        XCTAssertNil(error([0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01], .zlib))
        // A gzip header with reserved flags, and one with another method.
        XCTAssertEqual(error([0x1F, 0x8B, 0x08, 0x20, 0, 0, 0, 0, 0, 3, 0x03, 0x00, 0, 0, 0, 0, 0, 0, 0, 0], .gzip), .invalidHeader)
        XCTAssertEqual(error([0x1F, 0x8B, 0x07, 0x00, 0, 0, 0, 0, 0, 3, 0x03, 0x00, 0, 0, 0, 0, 0, 0, 0, 0], .gzip), .invalidHeader)
        XCTAssertNil(error([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0, 3, 0x03, 0x00, 0, 0, 0, 0, 0, 0, 0, 0], .gzip))
        // A gzip member whose length is wrong.
        XCTAssertEqual(error([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0, 3, 0x03, 0x00, 0, 0, 0, 0, 1, 0, 0, 0], .gzip), .lengthMismatch)
    }

    func testDamagedDataNeverCrashes() throws {
        // Changing bytes of valid data, and cutting it short, must throw or decompress to something, but never crash or
        // read outside the input.
        var generator = TestInputs.Generator(state: 42)
        for file in ["text-level6.zz", "text-level0.zz", "text-fixed.zz", "random-huffman.zz", "repeats-rle.zz", "text-window9.zz"] {
          let compressed = [UInt8](try Data(contentsOf: Self.resources.appendingPathComponent(file)).prefix(4000))
          for _ in 0..<1000 {
            var damaged = compressed
            for _ in 0..<(1 + Int(generator.next() % 4)) {
                let index = Int(generator.next() % UInt64(damaged.count))
                damaged[index] ^= UInt8(1 << (generator.next() % 8))
            }
            let count = Int(generator.next() % UInt64(damaged.count))
            let input = Array(damaged.prefix(count))
            _ = try? Inflate.zlib(input, limit: 1 << 20)
            _ = try? Inflate.deflate(input.dropFirst(2), limit: 1 << 20)
          }
        }
    }

    func testChecksums() {
        XCTAssertEqual(Inflate.adler32(Data("Wikipedia".utf8)), 0x11E6_0398)
        XCTAssertEqual(Inflate.adler32(Data()), 1)
        XCTAssertEqual(Inflate.crc32(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(Inflate.crc32(Data()), 0)

        // Checksums continued over a second part match the checksum of the whole.
        let data = TestInputs.randomBytes(100_003, seed: 5)
        let split = 54_321
        XCTAssertEqual(Inflate.adler32(data.suffix(from: split), initial: Inflate.adler32(data.prefix(split))), Inflate.adler32(data))
        XCTAssertEqual(Inflate.crc32(data.suffix(from: split), initial: Inflate.crc32(data.prefix(split))), Inflate.crc32(data))

        // Bytes of 0xFF are the worst case for the Adler-32 sums.
        let ones = Data(repeating: 0xFF, count: 100_000)
        var a: UInt64 = 1
        var b: UInt64 = 0
        for byte in ones {
            a = (a + UInt64(byte)) % 65521
            b = (b + a) % 65521
        }
        XCTAssertEqual(Inflate.adler32(ones), UInt32(b << 16 | a))
    }
}
