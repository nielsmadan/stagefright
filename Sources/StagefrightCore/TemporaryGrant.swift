import Darwin
import Foundation

public enum GrantMode: Equatable, Sendable, Codable {
    case untilSuccess
    case duration(seconds: Int)

    public init(_ value: String) throws {
        if value == "until-success" { self = .untilSuccess; return }
        let units: [Character: Int] = ["s": 1, "m": 60, "h": 3600, "d": 86400]
        let digits = value.dropLast()
        guard let suffix = value.last, let factor = units[suffix], !digits.isEmpty,
              digits.utf8.allSatisfy({ (48 ... 57).contains($0) }),
              let amount = Int(digits), amount > 0, amount <= Int(Int32.max) / factor else {
            throw RequestStoreError.invalidRequest("Use until-success or a positive duration such as 5m, 1h or 6h.")
        }
        self = .duration(seconds: amount * factor)
    }

    public var label: String {
        switch self {
        case .untilSuccess: "Until success"
        case .duration(let seconds): Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .wide))
        }
    }

    public init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .untilSuccess: try container.encode("until-success")
        case .duration(let seconds): try container.encode("\(seconds)s")
        }
    }
}

public struct TemporaryGrant: Codable, Sendable {
    let handleDigest: Data
    public let expiresAt: Date?

    private let bootID: UUID?
    private let continuousDeadline: Double?

    init(handleDigest: Data, mode: GrantMode, at date: Date) throws {
        self.handleDigest = handleDigest
        switch mode {
        case .untilSuccess:
            self.bootID = nil
            self.continuousDeadline = nil
            self.expiresAt = nil
        case .duration(let seconds):
            guard let boot = Self.currentBoot else {
                throw RequestStoreError.invalidRequest("Could not verify the system clock for a timed grant.")
            }
            self.bootID = boot
            self.continuousDeadline = Self.continuousSeconds + Double(seconds)
            self.expiresAt = date.addingTimeInterval(Double(seconds))
        }
    }

    func isValid(at date: Date) -> Bool {
        guard let expiresAt else { return true }
        guard let continuousDeadline, let bootID, bootID == Self.currentBoot else { return false }
        return date < expiresAt && Self.continuousSeconds < continuousDeadline
    }

    private static let currentBoot: UUID? = {
        var bytes = [CChar](repeating: 0, count: 64)
        var size = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return nil }
        return UUID(uuidString: String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }()

    private static var continuousSeconds: Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
}
