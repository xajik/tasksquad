import Foundation
import Yams

/// A parsed JSON or YAML value that keeps key order, so rows read as the agent wrote them.
public indirect enum StructuredValue: Sendable, Equatable {
    case map([(key: String, value: StructuredValue)]), seq([StructuredValue]), string(String), number(Double), bool(Bool), null

    public subscript(_ key: String) -> StructuredValue? {
        if case .map(let pairs) = self { return pairs.first { $0.key == key }?.value }
        return nil
    }
    public var string: String? { if case .string(let v) = self { return v }; return nil }
    public var number: Double? { if case .number(let v) = self { return v }; return nil }
    public var array: [StructuredValue]? { if case .seq(let v) = self { return v }; return nil }
    public var pairs: [(key: String, value: StructuredValue)]? { if case .map(let v) = self { return v }; return nil }
    var isContainer: Bool { switch self { case .map, .seq: true; default: false } }
    var isNonEmptyContainer: Bool { switch self { case .map(let p): !p.isEmpty; case .seq(let s): !s.isEmpty; default: false } }
    /// JavaScript truthiness, as the web checks `f.required`.
    var truthy: Bool {
        switch self {
        case .bool(let v): v
        case .number(let v): v != 0 && !v.isNaN
        case .string(let v): !v.isEmpty
        case .null: false
        case .map, .seq: true
        }
    }

    public static func == (a: Self, b: Self) -> Bool {
        switch (a, b) {
        case let (.map(x), .map(y)): x.count == y.count && zip(x, y).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        case let (.seq(x), .seq(y)): x == y
        case let (.string(x), .string(y)): x == y
        case let (.number(x), .number(y)): x == y || (x.isNaN && y.isNaN)
        case let (.bool(x), .bool(y)): x == y
        case (.null, .null): true
        default: false
        }
    }
}

/// Readable view of an agent message that is wholly JSON or YAML (web: lib/formatBody.ts).
public struct FormattedBody: Sendable, Equatable {
    public struct Row: Sendable, Equatable { public let label: String; public let value: String }
    public let headline: String?
    public let rows: [Row]
}

/// Ports of the web's lib/approval.ts and lib/formatBody.ts.
public enum StructuredBody {
    static let maxLength = 64 * 1024
    static let maxNodes = 10_000

    /// The parsed value when a whole message is JSON or YAML (optionally fenced); nil for ordinary text.
    public static func parse(_ body: String?) -> StructuredValue? {
        let text = (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf16.count <= maxLength else { return nil }
        var inner = text
        if let whole = text.wholeMatch(of: /(?i)```(?:ya?ml|json)?[ \t]*\n([\s\S]*?)\n```/) { inner = String(whole.1) }
        guard inner.firstMatch(of: /^\s*[{\[]/) != nil || inner.firstMatch(of: /^\s*[A-Za-z_][\w-]*:\s/) != nil else { return nil }
        guard let node = try? Yams.compose(yaml: inner) else { return nil }
        var budget = maxNodes
        guard let value = convert(node, &budget), value.isContainer else { return nil }
        return value
    }

    /// Node → value with YAML 1.2 core-schema scalars (web: `schema: 'core'`). Aliases are expanded
    /// under a node budget, which stands in for the web's alias ban against expansion bombs.
    private static func convert(_ node: Node, _ budget: inout Int) -> StructuredValue? {
        budget -= 1
        guard budget >= 0 else { return nil }
        switch node {
        case .scalar(let scalar): return resolve(scalar)
        case .alias: return nil
        case .sequence(let sequence):
            var items: [StructuredValue] = []
            for child in sequence { guard let v = convert(child, &budget) else { return nil }; items.append(v) }
            return .seq(items)
        case .mapping(let mapping):
            var pairs: [(key: String, value: StructuredValue)] = [], seen = Set<String>()
            for (key, child) in mapping {
                // Map keys must be scalar and unique, as the web parser requires.
                guard case .scalar(let k) = key, seen.insert(k.string).inserted, let v = convert(child, &budget) else { return nil }
                pairs.append((k.string, v))
            }
            return .map(pairs)
        }
    }

    private static func resolve(_ scalar: Node.Scalar) -> StructuredValue {
        let s = scalar.string
        if scalar.style != .plain && scalar.style != .any { return .string(s) }
        if scalar.tag.description == Tag.Name.str.rawValue { return .string(s) }
        if s.isEmpty || ["~", "null", "Null", "NULL"].contains(s) { return .null }
        if ["true", "True", "TRUE"].contains(s) { return .bool(true) }
        if ["false", "False", "FALSE"].contains(s) { return .bool(false) }
        if s.wholeMatch(of: /[-+]?[0-9]+/) != nil, let v = Double(s) { return .number(v) }
        if let m = s.wholeMatch(of: /0o([0-7]+)/), let v = Int(m.1, radix: 8) { return .number(Double(v)) }
        if let m = s.wholeMatch(of: /0x([0-9a-fA-F]+)/), let v = Int(m.1, radix: 16) { return .number(Double(v)) }
        if s.wholeMatch(of: /[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?/) != nil, let v = Double(s) { return .number(v) }
        if let m = s.wholeMatch(of: /([-+]?)\.(inf|Inf|INF)/) { return .number(m.1 == "-" ? -.infinity : .infinity) }
        if [".nan", ".NaN", ".NAN"].contains(s) { return .number(.nan) }
        return .string(s)
    }

    // MARK: formatBody.ts

    private static let headlineKeys = ["reason", "title", "summary", "description", "message", "body"]

    /// A headline and label/value rows for a message that is a JSON or YAML object; nil for ordinary text.
    public static func format(_ body: String?) -> FormattedBody? {
        guard let pairs = parse(body)?.pairs, !pairs.isEmpty else { return nil }
        let key = headlineKeys.first { k in pairs.first { $0.key == k }?.value.string?.isEmpty == false }
        let rows = pairs.filter { $0.key != key }.map { pair -> FormattedBody.Row in
            if pair.key == "needs_input" { return .init(label: "Needs your input", value: scalar(pair.value["title"] ?? .string("Input requested"))) }
            return .init(label: label(pair.key), value: render(pair.value))
        }
        return FormattedBody(headline: key.flatMap { k in pairs.first { $0.key == k }?.value.string }, rows: rows)
    }

    static func label(_ key: String) -> String {
        let spaced = key.replacing(/[_-]+/, with: " ")
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }

    /// JavaScript's String(value), with an em dash for null.
    static func scalar(_ value: StructuredValue) -> String {
        switch value {
        case .null: "—"
        case .string(let s): s
        case .bool(let b): b ? "true" : "false"
        case .number(let n): jsNumber(n)
        case .map: "[object Object]"
        case .seq(let items): items.map { if case .null = $0 { "" } else { scalar($0) } }.joined(separator: ",")
        }
    }

    static func jsNumber(_ n: Double) -> String {
        if n.isNaN { return "NaN" }
        if n.isInfinite { return n < 0 ? "-Infinity" : "Infinity" }
        if n == n.rounded(), abs(n) < 1e21 { return String(format: "%.0f", n) }
        return "\(n)"
    }

    static func render(_ value: StructuredValue) -> String {
        if let items = value.array {
            if items.isEmpty { return "none" }
            if items.allSatisfy({ !$0.isContainer }) { return items.map { "• " + scalar($0) }.joined(separator: "\n") }
            return items.enumerated().map { i, x in
                "\(i + 1). " + (x.isContainer ? render(x).replacingOccurrences(of: "\n", with: "\n   ") : scalar(x))
            }.joined(separator: "\n")
        }
        if case .map = value { return yaml(value).trimmingCharacters(in: .whitespacesAndNewlines) }
        return scalar(value)
    }

    /// Block-style YAML, close to the web's `stringify(value, { lineWidth: 0 })`.
    static func yaml(_ value: StructuredValue, indent: Int = 0) -> String {
        let pad = String(repeating: " ", count: indent)
        switch value {
        case .map(let pairs):
            if pairs.isEmpty { return "{}\n" }
            return pairs.map { pair in
                let key = yamlString(pair.key)
                guard pair.value.isNonEmptyContainer else { return pad + key + ": " + inline(pair.value, indent: indent) + "\n" }
                return pad + key + ":\n" + yaml(pair.value, indent: indent + 2)
            }.joined()
        case .seq(let items):
            if items.isEmpty { return "[]\n" }
            return items.map { item in
                guard item.isNonEmptyContainer else { return pad + "- " + inline(item, indent: indent) + "\n" }
                return pad + "- " + yaml(item, indent: indent + 2).dropFirst(indent + 2)
            }.joined()
        default: return pad + inline(value, indent: indent) + "\n"
        }
    }

    private static func inline(_ value: StructuredValue, indent: Int) -> String {
        switch value {
        case .map: return "{}"
        case .seq: return "[]"
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let n): return n.isNaN ? ".nan" : n.isInfinite ? (n < 0 ? "-.inf" : ".inf") : jsNumber(n)
        case .string(let s):
            if s.contains("\n") {
                let pad = String(repeating: " ", count: indent + 2)
                return (s.hasSuffix("\n") ? "|\n" : "|-\n") + s.split(separator: "\n", omittingEmptySubsequences: false)
                    .dropLast(s.hasSuffix("\n") ? 1 : 0).map { $0.isEmpty ? "" : pad + $0 }.joined(separator: "\n")
            }
            return yamlString(s)
        }
    }

    /// A plain scalar when it reads back as the same string, otherwise double-quoted.
    static func yamlString(_ s: String) -> String {
        let risky = s.isEmpty || s.firstMatch(of: /^[\s\-?:,\[\]{}#&*!|>'"%@`]|\s$|:$|: |\s#|[\x00-\x1f]/) != nil
        return risky || resolvePlain(s) != .string(s) ? quoted(s) : s
    }

    private static func resolvePlain(_ s: String) -> StructuredValue { resolve(Node.Scalar(s, .implicit, .plain)) }

    /// A JSON string literal, which is also a valid YAML double-quoted scalar.
    static func quoted(_ s: String) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(s)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }
}

// MARK: - approval.ts

public struct ApprovalOption: Sendable, Equatable, Identifiable { public let id: String; public let label: String }
public struct ApprovalField: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable { case radio, checkbox, text }
    public let id: String
    public let type: Kind
    public let label: String
    public let required: Bool
    public let maxLength: Int?
    public let options: [ApprovalOption]
}
public struct ApprovalRequest: Sendable, Equatable {
    public let title: String
    public let reason: String?
    public let fields: [ApprovalField]
}
public enum ApprovalAnswer: Sendable, Equatable {
    case one(String), many([String])
    var isEmpty: Bool { switch self { case .one(let s): s.isEmpty; case .many(let a): a.isEmpty } }
}

public extension ApprovalRequest {
    /// A `needs_input` request in an agent message: wholly JSON/YAML, or a fenced block inside the text.
    static func extract(from body: String?) -> ApprovalRequest? {
        var candidates = [StructuredBody.parse(body)]
        if let fenced = (body ?? "").firstMatch(of: /(?i)```(?:ya?ml|json)[ \t]*\n([\s\S]*?)\n```/) {
            candidates.append(StructuredBody.parse(String(fenced.1)))
        }
        for value in candidates {
            if let request = value?["needs_input"].flatMap(ApprovalRequest.init(validating:)) { return request }
        }
        return nil
    }

    /// Nil unless the value passes the web's `valid()` rules.
    init?(validating value: StructuredValue) {
        guard let title = value["title"]?.string, !title.isEmpty, let rawFields = value["fields"]?.array, rawFields.count <= 8 else { return nil }
        var seen = Set<String>(), fields: [ApprovalField] = []
        for f in rawFields {
            guard let id = f["id"]?.string, id.wholeMatch(of: /[A-Za-z][A-Za-z0-9_-]*/) != nil, seen.insert(id).inserted,
                  let label = f["label"]?.string, !label.isEmpty,
                  let type = f["type"]?.string.flatMap(ApprovalField.Kind.init(rawValue:)) else { return nil }
            let rawOptions = f["options"]?.array ?? []
            var options: [ApprovalOption] = []
            if type == .text {
                guard rawOptions.isEmpty else { return nil }
            } else {
                guard rawOptions.count >= (type == .radio ? 2 : 1), rawOptions.count <= 12 else { return nil }
                for o in rawOptions {
                    guard let oid = o["id"]?.string, !oid.isEmpty, let olabel = o["label"]?.string, !olabel.isEmpty else { return nil }
                    options.append(.init(id: oid, label: olabel))
                }
                guard Set(options.map(\.id)).count == options.count else { return nil }
            }
            fields.append(.init(id: id, type: type, label: label, required: f["required"]?.truthy ?? false,
                                maxLength: f["max_length"]?.number.map { Int($0) }, options: options))
        }
        self.init(title: title, reason: value["reason"]?.string, fields: fields)
    }

    /// Why the answers cannot be sent yet, or nil when complete.
    func validate(_ answers: [String: ApprovalAnswer], maxReplyLength: Int? = nil) -> String? {
        for f in fields {
            let a = answers[f.id]
            if f.required, a?.isEmpty ?? true { return "Answer required: \(f.label)" }
            if f.type == .text, case .one(let s)? = a, s.utf16.count > (f.maxLength ?? 1000) { return "Too long: \(f.label)" }
        }
        if let maxReplyLength, response(answers).utf16.count > maxReplyLength {
            return "These answers exceed the \(maxReplyLength)-character reply limit after formatting. Shorten the text answers and try again."
        }
        return nil
    }

    /// The reply: a YAML `approval_response` keyed by field id; unanswered optional fields are left out.
    func response(_ answers: [String: ApprovalAnswer]) -> String {
        var lines = ["approval_response:", "  title: " + StructuredBody.quoted(title)]
        let given = fields.compactMap { f in answers[f.id].flatMap { $0.isEmpty ? nil : (f.id, $0) } }
        if given.isEmpty { lines.append("  answers: {}") } else {
            lines.append("  answers:")
            for (id, answer) in given {
                switch answer {
                case .one(let s): lines.append("    \(id): " + StructuredBody.quoted(s))
                case .many(let items): lines.append("    \(id):"); lines += items.map { "      - " + StructuredBody.quoted($0) }
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
