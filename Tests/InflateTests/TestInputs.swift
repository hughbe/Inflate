import Foundation

/// The inputs that Scripts/make-test-data.py compressed, made by the same generator.
enum TestInputs {
    struct Generator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    static let words = ["the", "message", "from", "to", "subject", "calendar", "meeting", "attachment", "inflate", "deflate",
                        "block", "stored", "fixed", "dynamic", "huffman", "code", "length", "distance", "literal", "window",
                        "a", "of", "and", "in", "is", "for", "with", "on", "at", "by",
                        "\n", "Alice", "Bob", "Carol", "2026", "12", "17", "rights", "protected", "outlook"]

    static func randomBytes(_ count: Int, seed: UInt64) -> Data {
        var generator = Generator(state: seed)
        return Data((0..<count).map { _ in UInt8(generator.next() >> 56) })
    }

    static func text(_ count: Int, seed: UInt64) -> Data {
        var generator = Generator(state: seed)
        var out = Data()
        while out.count < count {
            out.append(contentsOf: words[Int(generator.next() % UInt64(words.count))].utf8)
            out.append(0x20)
        }
        return out.prefix(count)
    }

    static func repeats(_ count: Int) -> Data {
        var out = Data(repeating: 0x61, count: 30000)
        for period in 2..<8 {
            let pattern = Data((0..<period).map { UInt8(0x41 + $0) })
            var repeated = Data()
            for _ in 0...(10000 / period) {
                repeated.append(pattern)
            }
            out.append(repeated.prefix(10000))
        }
        out.append(text(count - out.count, seed: 7))
        return out.prefix(count)
    }

    static let dictionary = text(2_000, seed: 99)

    static func input(named name: String) -> Data {
        switch name {
        case "empty":
            return Data()
        case "byte":
            return Data("x".utf8)
        case "text":
            return text(120_000, seed: 1)
        case "random":
            return randomBytes(40_000, seed: 2)
        case "repeats":
            return repeats(120_000)
        case "text-5000":
            return text(120_000, seed: 1).prefix(5000)
        case "text-5000-twice":
            let part = text(120_000, seed: 1).prefix(5000)
            return part + part
        default:
            fatalError("No input named \(name)")
        }
    }
}
