import StagefrightCore

struct OutputCapture {
    private let secret: [UInt8]
    private let fallback: [Int]
    private let replacement: [UInt8]
    private var matched = 0
    private var retained: [UInt8] = []
    private(set) var truncated = false

    init(token: String) {
        self.secret = Array(token.utf8)
        self.fallback = Self.prefixLengths(secret)
        self.replacement = Array(Self.marker(for: secret, scalars: token.unicodeScalars).utf8)
    }

    mutating func append(_ bytes: UnsafeBufferPointer<UInt8>) {
        for byte in bytes {
            if truncated { break }
            while matched > 0, byte != secret[matched] {
                let suffix = fallback[matched - 1]
                retain(secret.prefix(matched - suffix))
                matched = suffix
            }
            if byte == secret[matched] {
                matched += 1
                if matched == secret.count {
                    retain(replacement)
                    matched = 0
                }
            } else {
                retain(CollectionOfOne(byte))
            }
        }
    }

    mutating func finish(reachedEOF: Bool) -> String {
        if reachedEOF {
            retain(secret.prefix(matched))
        } else {
            truncated = true
        }
        if let text = String(validating: retained, as: UTF8.self) { return text }

        let repaired = Array(String(decoding: retained, as: UTF8.self).utf8)
        let wasTruncated = truncated
        retained.removeAll(keepingCapacity: true)
        matched = 0
        truncated = false
        repaired.withUnsafeBufferPointer { append($0) }
        retain(secret.prefix(matched))
        truncated = truncated || wasTruncated
        if let text = String(validating: retained, as: UTF8.self) { return text }

        // The second pass starts with valid UTF-8, so only the clipped final scalar can be invalid.
        var end = retained.count - 1
        while end > 0, retained[end] & 0xC0 == 0x80 { end -= 1 }
        return String(validating: retained[..<end], as: UTF8.self) ?? ""
    }

    private mutating func retain(_ bytes: some Collection<UInt8>) {
        let remaining = StagefrightLimits.outputBytes - retained.count
        retained.append(contentsOf: bytes.prefix(remaining))
        truncated = truncated || bytes.count > remaining
    }

    private static func prefixLengths(_ pattern: [UInt8]) -> [Int] {
        var lengths = Array(repeating: 0, count: pattern.count)
        for index in pattern.indices.dropFirst() {
            var prefix = lengths[index - 1]
            while prefix > 0, pattern[index] != pattern[prefix] {
                prefix = lengths[prefix - 1]
            }
            lengths[index] = prefix + (pattern[index] == pattern[prefix] ? 1 : 0)
        }
        return lengths
    }

    private static func marker(for secret: [UInt8], scalars: String.UnicodeScalarView) -> String {
        let label = "[REDACTED]"
        let bytes = label.utf8
        guard secret.contains(UInt8(ascii: "[")) || secret.contains(UInt8(ascii: "]"))
            || bytes.indices.contains(where: { bytes[$0...].starts(with: secret) }) else { return label }
        let characters = Set(scalars)
        let separator = "■◆✱".unicodeScalars.first { !characters.contains($0) }
            ?? (0xE000 ... 0xF8FF).lazy.compactMap(Unicode.Scalar.init).first { !characters.contains($0) }
        return separator.map(String.init) ?? "\u{0}"
    }
}
