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
        guard (1...32).contains(fields.count), reply.utf8.count <= 1_048_576 else { return false }
        let data = Data(reply.utf8)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == fields.count else { return false }
        let typesMatch = fields.allSatisfy { key, kind in
            guard let item = object[key] else { return false }
            if kind == .string { return item is String }
            guard let n = item as? NSNumber else { return false }
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return kind == .boolean }
            return n.doubleValue.isFinite && (kind == .integer || kind == .number)
        }
        return typesMatch && acceptsFieldTokens(data)
    }

    // Foundation validates the structure and scalar types first. Read the
    // member names and original number tokens before NSNumber can round them.
    private func acceptsFieldTokens(_ data: Data) -> Bool {
        var offset = data.startIndex
        let end = data.endIndex
        var seen = Set<String>()

        func isWhitespace(_ byte: UInt8) -> Bool {
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0D: true
            default: false
            }
        }
        func skipWhitespace() {
            while offset < end && isWhitespace(data[offset]) { offset += 1 }
        }
        func take(_ character: Unicode.Scalar) -> Bool {
            skipWhitespace()
            guard offset < end && data[offset] == UInt8(ascii: character) else { return false }
            offset += 1
            return true
        }
        func quotedRange() -> Range<Int>? {
            guard take("\"") else { return nil }
            let start = offset - 1
            while offset < end && data[offset] != UInt8(ascii: "\"") {
                offset += data[offset] == UInt8(ascii: "\\") ? 2 : 1
            }
            guard offset < end else { return nil }
            offset += 1
            return start..<offset
        }

        guard take("{") else { return false }
        for field in 1...fields.count {
            guard let name = quotedRange(),
                  let key = try? JSONDecoder().decode(String.self, from: data[name]),
                  let kind = fields[key], seen.insert(key).inserted, take(":") else { return false }
            if kind == .string {
                guard quotedRange() != nil else { return false }
            } else {
                skipWhitespace()
                let start = offset
                while offset < end && !isWhitespace(data[offset]) &&
                    data[offset] != UInt8(ascii: ",") && data[offset] != UInt8(ascii: "}") { offset += 1 }
                guard offset > start else { return false }
                if kind == .integer && !Self.isInteger(String(decoding: data[start..<offset], as: UTF8.self)) {
                    return false
                }
            }
            guard take(field == fields.count ? "}" : ",") else { return false }
        }
        skipWhitespace()
        return offset == end
    }

    private static func isInteger(_ token: String) -> Bool {
        let parts = token.split(maxSplits: 1) { $0 == "e" || $0 == "E" }
        let significand = parts[0].drop(while: { $0 == "-" }).split(separator: ".")
        let fractionalDigits = significand.count == 2 ? significand[1].count : 0
        let digits = significand.joined()
        guard digits.contains(where: { $0 != "0" }) else { return true }
        let trailingZeros = digits.reversed().prefix(while: { $0 == "0" }).count
        guard parts.count == 2 else { return trailingZeros >= fractionalDigits }
        let exponent = Int(parts[1]) ?? (parts[1].first == "-" ? Int.min : Int.max)
        return exponent >= fractionalDigits - trailingZeros
    }
}
