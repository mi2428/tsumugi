// Minimal JSON value tree for wire frames whose shape is heterogeneous
// (JSON-RPC envelopes, flat event payloads). Serialization is compact,
// deterministic (object keys sorted), and always emits valid JSON (no NaN /
// Infinity on the wire, SPEC_TUI 4.1).

import Foundation

public enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

extension JSONValue {
    public var objectValue: [String: JSONValue]? {
        if case .object(let object) = self { return object }
        return nil
    }

    public var stringValue: String? {
        if case .string(let string) = self { return string }
        return nil
    }

    public var intValue: Int64? {
        switch self {
        case .int(let value): return value
        case .double(let value) where value == value.rounded() && abs(value) < 9.2e18:
            return Int64(value)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let values) = self { return values }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }

    /// Parse a complete JSON document. Returns nil for malformed JSON.
    public static func parse(_ data: Data) -> JSONValue? {
        guard let any = try? JSONSerialization.jsonObject(with: data),
            JSONSerialization.isValidJSONObject([any])
        else { return nil }
        return JSONValue(any)
    }

    public static func parse(_ string: String) -> JSONValue? {
        parse(Data(string.utf8))
    }

    init(_ any: Any) {
        switch any {
        case is NSNull:
            self = .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if let exact = Int64(exactly: number) {
                self = .int(exact)
            } else {
                self = .double(number.doubleValue)
            }
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            self = .array(array.map { JSONValue($0) })
        case let object as [String: Any]:
            self = .object(object.mapValues { JSONValue($0) })
        default:
            self = .null
        }
    }

    public func serialized() -> String {
        var out = ""
        serialize(into: &out)
        return out
    }

    public func serializedData() -> Data {
        Data(serialized().utf8)
    }

    /// Decode the value into a typed DTO (used for params/result payloads).
    public func decoded<T: Decodable>(as type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: serializedData())
    }

    private func serialize(into out: inout String) {
        switch self {
        case .null: out += "null"
        case .bool(let value): out += value ? "true" : "false"
        case .int(let value): out += String(value)
        case .double(let value):
            if value.isFinite {
                out += String(value)
            } else {
                out += "null"
            }
        case .string(let value):
            JSONValue.serializeString(value, into: &out)
        case .array(let values):
            out += "["
            for (index, value) in values.enumerated() {
                if index > 0 { out += "," }
                value.serialize(into: &out)
            }
            out += "]"
        case .object(let object):
            out += "{"
            for (index, key) in object.keys.sorted().enumerated() {
                if index > 0 { out += "," }
                JSONValue.serializeString(key, into: &out)
                out += ":"
                object[key]!.serialize(into: &out)
            }
            out += "}"
        }
    }

    private static func serializeString(_ value: String, into out: inout String) {
        out += "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }
}

extension Encodable {
    /// Encode a DTO into its JSONValue form (wire results/params).
    public var jsonValue: JSONValue {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(self),
            let value = JSONValue.parse(data)
        else { return .null }
        return value
    }
}
