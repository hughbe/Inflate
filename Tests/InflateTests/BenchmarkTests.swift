import Foundation
import XCTest
@testable import Inflate
#if canImport(Compression)
import Compression
#endif
#if canImport(zlib)
import zlib
#endif

/// Measures how fast zlib files decompress. Set INFLATE_BENCHMARK to a folder of .zz files to run it, and build in
/// release: INFLATE_BENCHMARK=folder swift test -c release --filter BenchmarkTests
///
/// Each decoder runs 21 times, taking turns, and the fastest run of each counts, so that other work on the machine
/// affects both alike.
final class BenchmarkTests: XCTestCase {
    func testSpeed() throws {
        guard let folder = ProcessInfo.processInfo.environment["INFLATE_BENCHMARK"] else {
            throw XCTSkip("Set INFLATE_BENCHMARK to a folder of .zz files to measure speed.")
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".zz") }.sorted()
        for file in files {
            let compressed = try Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(file))
            let output = try Inflate.zlib(compressed)
            let megabytes = Double(output.count) / 1_000_000

            var runs: [String: () -> Void] = [
                "Inflate": { _ = try! Inflate.zlib(compressed) },
                "Adler-32": { _ = Inflate.adler32(output) },
            ]
            #if canImport(Compression)
            // Apple's decoder reads deflate data without the zlib header, and doesn't check the Adler-32 checksum.
            runs["Compression framework"] = {
                compressed.withUnsafeBytes { input in
                    let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: output.count)
                    defer { destination.deallocate() }
                    let written = compression_decode_buffer(destination, output.count, input.baseAddress! + 2, input.count - 6, nil, COMPRESSION_ZLIB)
                    precondition(written == output.count)
                }
            }
            #endif
            #if canImport(zlib)
            runs["zlib \(String(cString: zlibVersion()))"] = {
                compressed.withUnsafeBytes { input in
                    let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: output.count)
                    defer { destination.deallocate() }
                    var length = uLongf(output.count)
                    let status = uncompress(destination, &length, input.baseAddress!.assumingMemoryBound(to: Bytef.self), uLong(input.count))
                    precondition(status == Z_OK && length == output.count)
                }
            }
            #endif
            runs["CRC-32"] = { _ = Inflate.crc32(output) }

            var best: [String: Double] = [:]
            for _ in 0..<21 {
                for (name, run) in runs {
                    let start = DispatchTime.now().uptimeNanoseconds
                    run()
                    let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
                    best[name] = min(best[name] ?? .infinity, seconds)
                }
            }
            var line = "\(file): \(String(format: "%.1f", megabytes)) MB."
            for name in best.keys.sorted() {
                line += " \(name) \(Int(megabytes / best[name]!)) MB/s."
            }
            if let apple = best["Compression framework"] {
                line += " Inflate takes \(String(format: "%.2f", best["Inflate"]! / apple)) times as long as the Compression framework."
            }
            print(line)
        }
    }
}
