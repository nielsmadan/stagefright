import Foundation

struct JSONLine {
    private let bytes: [UInt8]
    private var index = 0

    static func decode(_ data: Data) throws -> Any {
        guard String(data: data, encoding: .utf8) != nil,
              !data.contains(10), !data.contains(13) else { throw InvalidJSON() }
        var line = Self(bytes: Array(data))
        try line.value(depth: 0)
        line.skipSpace()
        guard line.index == data.count else { throw InvalidJSON() }
        return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    private var next: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func value(depth: Int) throws {
        guard depth <= 64 else { throw InvalidJSON() }
        skipSpace()
        switch next {
        case 123: try object(depth: depth + 1)
        case 91: try array(depth: depth + 1)
        case 34: _ = try quotedString()
        default:
            let start = index
            while let next, ![9, 32, 44, 93, 125].contains(next) { index += 1 }
            guard index > start else { throw InvalidJSON() }
        }
    }

    private mutating func object(depth: Int) throws {
        index += 1
        skipSpace()
        if consume(125) { return }
        var names: Set<String> = []
        repeat {
            skipSpace()
            let name = try quotedString()
            let decoded = try JSONDecoder().decode(String.self, from: Data(bytes[name]))
            guard names.insert(decoded).inserted else { throw InvalidJSON() }
            skipSpace()
            guard consume(58) else { throw InvalidJSON() }
            try value(depth: depth)
            skipSpace()
        } while consume(44)
        guard consume(125) else { throw InvalidJSON() }
    }

    private mutating func array(depth: Int) throws {
        index += 1
        skipSpace()
        if consume(93) { return }
        repeat {
            try value(depth: depth)
            skipSpace()
        } while consume(44)
        guard consume(93) else { throw InvalidJSON() }
    }

    private mutating func quotedString() throws -> Range<Int> {
        let start = index
        guard consume(34) else { throw InvalidJSON() }
        while let next {
            index += 1
            if next == 34 { return start ..< index }
            if next == 92 {
                guard index < bytes.count else { throw InvalidJSON() }
                index += 1
            } else if next < 32 {
                throw InvalidJSON()
            }
        }
        throw InvalidJSON()
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard next == byte else { return false }
        index += 1
        return true
    }

    private mutating func skipSpace() {
        while next == 32 || next == 9 { index += 1 }
    }
}

private struct InvalidJSON: Error {}
