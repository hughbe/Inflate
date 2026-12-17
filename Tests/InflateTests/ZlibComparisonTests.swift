#if canImport(zlib)
import Foundation
import XCTest
import zlib
@testable import Inflate

/// Compresses generated data with the system's zlib at many settings, and checks that Inflate decompresses it to the
/// same data. Only on platforms where Swift can import zlib, such as Apple's.
final class ZlibComparisonTests: XCTestCase {
    func testDecompressesWhatTheSystemZlibCompresses() throws {
        var generator = TestInputs.Generator(state: 2026)
        for round in 0..<300 {
            let size = Int(generator.next() % 200_000)
            let input: Data
            switch generator.next() % 4 {
            case 0:
                input = TestInputs.text(size, seed: generator.next())
            case 1:
                input = TestInputs.randomBytes(size, seed: generator.next())
            case 2:
                // Bytes from a small alphabet, with runs, which give short distances and long matches.
                var bytes = [UInt8]()
                bytes.reserveCapacity(size)
                while bytes.count < size {
                    let byte = UInt8(generator.next() % 4)
                    let run = Int(generator.next() % 40)
                    bytes.append(contentsOf: repeatElement(byte, count: min(run, size - bytes.count)))
                }
                input = Data(bytes)
            default:
                // Text with random bytes mixed in.
                var bytes = [UInt8](TestInputs.text(size, seed: generator.next()))
                for _ in 0..<(size / 50) {
                    bytes[Int(generator.next() % UInt64(size))] = UInt8(generator.next() >> 56)
                }
                input = Data(bytes)
            }

            let level = Int32(generator.next() % 10)
            let windowBits = Int32(9 + generator.next() % 7)
            let memoryLevel = Int32(1 + generator.next() % 9)
            let strategies = [Z_DEFAULT_STRATEGY, Z_FILTERED, Z_HUFFMAN_ONLY, Z_RLE, Z_FIXED]
            let strategy = strategies[Int(generator.next() % UInt64(strategies.count))]
            let compressed = try compress(input, level: level, windowBits: windowBits, memoryLevel: memoryLevel, strategy: strategy)

            let settings = "round \(round): \(input.count) bytes, level \(level), window \(windowBits), memory \(memoryLevel), strategy \(strategy)"
            XCTAssertEqual(try Inflate.zlib(compressed), input, settings)
            XCTAssertEqual(try Inflate.zlib(compressed, limit: input.count), input, settings)
            if !input.isEmpty {
                XCTAssertThrowsError(try Inflate.zlib(compressed, limit: input.count - 1), settings)
            }
        }
    }

    private func compress(_ input: Data, level: Int32, windowBits: Int32, memoryLevel: Int32, strategy: Int32) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, level, Z_DEFLATED, windowBits, memoryLevel, strategy, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw XCTSkip("zlib couldn't start compressing")
        }
        defer {
            deflateEnd(&stream)
        }
        var output = Data(count: Int(deflateBound(&stream, uLong(input.count))))
        let status = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(destination.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        XCTAssertEqual(status, Z_STREAM_END)
        return output.prefix(Int(stream.total_out))
    }
}
#endif
