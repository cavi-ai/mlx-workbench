import Foundation

/// A strict object with required, named scalar fields. The same definition drives
/// generation and the final check, including when an endpoint ignores the request.
struct ReplySchema: Codable, Equatable, Sendable {
    enum Scalar: String, Codable, Sendable { case string, boolean, number, integer }
    let fields: [String: Scalar]

    enum Issue: LocalizedError {
        case definition, mismatch
        var errorDescription: String? {
            switch self {
            case .definition:
                "Use 1–32 unique fields. Enter one name and type per line, such as score: number. Types are string, boolean, number and integer."
            case .mismatch:
                "The reply did not match the requested JSON schema. Check the server’s structured output support."
            }
        }
    }

    init(_ definition: String) throws {
        guard definition.utf8.count <= 8192 else { throw Issue.definition }
        var result: [String: Scalar] = [:]
        for line in definition.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let type = Scalar(rawValue: parts[1]), result[parts[0]] == nil else {
                throw Issue.definition
            }
            result[parts[0]] = type
        }
        fields = result
        try validate()
    }

    func validate() throws {
        guard (1...32).contains(fields.count), fields.keys.allSatisfy({ key in
            (1...128).contains(key.utf8.count) && !key.contains(":") &&
                key == key.trimmingCharacters(in: .whitespacesAndNewlines) &&
                !key.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0) }
        }) else { throw Issue.definition }
    }

    var definition: String {
        fields.map { "\($0.key): \($0.value.rawValue)" }.sorted().joined(separator: "\n")
    }

    func responseFormat() throws -> [String: Any] {
        try validate()
        let schema: [String: Any] = [
            "type": "object", "properties": fields.mapValues { ["type": $0.rawValue] },
            "required": fields.keys.sorted(), "additionalProperties": false
        ]
        return ["type": "json_schema", "json_schema": ["name": "reply", "strict": true, "schema": schema]]
    }

    func accepts(_ reply: String) -> Bool {
        guard reply.utf8.count <= 1_048_576,
              let object = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any],
              object.count == fields.count else { return false }
        return fields.allSatisfy { key, kind in
            guard let item = object[key] else { return false }
            if kind == .string { return item is String }
            guard let n = item as? NSNumber else { return false }
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return kind == .boolean }
            guard n.doubleValue.isFinite else { return false }
            if kind == .integer {
                var original = n.decimalValue, whole = Decimal()
                NSDecimalRound(&whole, &original, 0, .plain)
                return whole == original
            }
            return kind == .number
        }
    }
}
