import Foundation

struct ReviewSelection: Equatable {
    struct Presentation: Hashable {
        let requestID: UUID
        let generation: UInt64
    }

    private(set) var presentation: Presentation?
    private(set) var isPresented = false
    private(set) var isEndVisible = false
    private var generation: UInt64 = 0

    var id: UUID? { presentation?.requestID }

    mutating func select(_ id: UUID?) {
        guard id != self.id else { return }
        present(id)
    }

    mutating func invalidatePresentation() {
        present(id)
    }

    private mutating func present(_ id: UUID?) {
        generation &+= 1
        presentation = id.map { Presentation(requestID: $0, generation: generation) }
        isPresented = false
        isEndVisible = false
    }

    mutating func reconcile(previous: [UUID], pending: [UUID]) {
        if let id, pending.contains(id) { return }
        let priorIndex = id.flatMap { previous.firstIndex(of: $0) } ?? 0
        select(pending.isEmpty ? nil : pending[min(priorIndex, pending.count - 1)])
    }

    mutating func setPresented(_ visible: Bool, for presentation: Presentation) {
        guard presentation == self.presentation else { return }
        isPresented = visible
        if !visible { isEndVisible = false }
    }

    mutating func setEndVisible(_ visible: Bool, for presentation: Presentation) {
        guard presentation == self.presentation else { return }
        isEndVisible = visible
    }

    func canAct(on presentation: Presentation, requiresEnd: Bool) -> Bool {
        presentation == self.presentation && isPresented && (!requiresEnd || isEndVisible)
    }
}

enum ReviewText {
    static func command(executable: String, arguments: [String]) -> String {
        let name = (executable as NSString).lastPathComponent
        let visible = arguments.prefix(6)
        var parts = ([name] + visible).map(compactLiteral)
        if visible.count < arguments.count { parts.append("…") }
        return parts.joined(separator: " ")
    }

    static func compactLiteral(_ text: String) -> String {
        let prefix = text.unicodeScalars.prefix(64)
        let value = literal(String(prefix))
        return prefix.endIndex == text.unicodeScalars.endIndex ? value : value + "…"
    }

    static func literal(_ text: String) -> String {
        let escaped = text.unicodeScalars.map { scalar in
            switch scalar.value {
            case 0x09: "\\t"
            case 0x0A: "\\n"
            case 0x0D: "\\r"
            case 0x20: "\\x20"
            case 0x22: "\\\""
            case 0x5C: "\\\\"
            case 0x21 ... 0x7E: String(scalar)
            default: escape(scalar)
            }
        }.joined()
        return "\"\(escaped)\""
    }

    static func narrative(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            if scalar.value == 0x0A { return "\n" }
            if scalar.properties.isDefaultIgnorableCodePoint { return escape(scalar) }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return escape(scalar)
            default: return String(scalar)
            }
        }.joined()
    }

    private static func escape(_ scalar: Unicode.Scalar) -> String {
        "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
    }
}
