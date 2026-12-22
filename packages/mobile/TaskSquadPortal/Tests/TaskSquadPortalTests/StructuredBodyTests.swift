import XCTest
@testable import TaskSquadPortal

/// Ports of the web's formatBody.test.ts and approval.test.ts, so structured agent
/// replies and approval requests behave the same on iOS, macOS and the web.
final class StructuredBodyTests: XCTestCase {
    static let body = """
    needs_input:
      title: "Approve interview plan"
      fields:
        - {id: market, type: radio, label: "Market?", required: true, options: [{id: us, label: "US"}, {id: uk, label: "UK"}]}
        - {id: channels, type: checkbox, label: "Channels", options: [{id: x, label: "X"}, {id: reddit, label: "Reddit"}]}
        - {id: notes, type: text, label: "Notes", max_length: 10}

    """

    // MARK: formatBody.test.ts

    func testFormatLeavesOrdinaryTextAlone() {
        XCTAssertNil(StructuredBody.format("Done. Tests pass."))
        XCTAssertNil(StructuredBody.format("[1,2,3]"))
        XCTAssertNil(StructuredBody.format("Note: this is prose, not YAML: really"))
    }

    func testFormatTurnsJSONOrYAMLIntoHeadlineAndRows() throws {
        let f = try XCTUnwrap(StructuredBody.format(#"{"decision":"blocked","reason":"Approvals missing","checks":["a","b"],"nested":{"x":1}}"#))
        XCTAssertEqual(f.headline, "Approvals missing")
        XCTAssertEqual(f.rows.map(\.label), ["Decision", "Checks", "Nested"])
        XCTAssertEqual(f.rows[1].value, "• a\n• b")
        XCTAssertEqual(f.rows[2].value, "x: 1")
        XCTAssertEqual(StructuredBody.format("title: \"Plan\"\nstatus: ok")?.headline, "Plan")
    }

    func testFormatKeepsKeyOrderAndRendersLists() throws {
        let f = try XCTUnwrap(StructuredBody.format("""
        zeta_value: 1
        alpha-key: yes
        empty: []
        steps:
          - name: build
            ok: true
          - name: test
            ok: false
        needs_input:
          title: Pick one
        missing: null
        """))
        XCTAssertNil(f.headline)
        XCTAssertEqual(f.rows.map(\.label), ["Zeta value", "Alpha key", "Empty", "Steps", "Needs your input", "Missing"])
        // Core schema: `yes` is a string, not a boolean.
        XCTAssertEqual(f.rows[1].value, "yes")
        XCTAssertEqual(f.rows[2].value, "none")
        XCTAssertEqual(f.rows[3].value, "1. name: build\n   ok: true\n2. name: test\n   ok: false")
        XCTAssertEqual(f.rows[4].value, "Pick one")
        XCTAssertEqual(f.rows[5].value, "—")
    }

    func testNestedValuesEmitAsYAML() {
        let value = StructuredValue.map([("a", .string("x: y")), ("b", .seq([.number(1.5), .string("true")])), ("c", .map([("d", .string("two\nlines"))]))])
        XCTAssertEqual(StructuredBody.render(value), "a: \"x: y\"\nb:\n  - 1.5\n  - \"true\"\nc:\n  d: |-\n    two\n    lines")
    }

    // MARK: approval.test.ts

    func testParseDetectsWholeMessagesOnly() {
        XCTAssertNil(StructuredBody.parse("Finished the task, all good."))
        XCTAssertEqual(StructuredBody.parse(#"{"a":1}"#), .map([("a", .number(1))]))
        XCTAssertEqual(StructuredBody.parse("```yaml\na: 1\n```"), .map([("a", .number(1))]))
        XCTAssertEqual(StructuredBody.parse("reason: \"x\"\nbody: y"), .map([("reason", .string("x")), ("body", .string("y"))]))
        XCTAssertNil(StructuredBody.parse("a: 1\na: 2"), "duplicate keys are rejected, as on the web")
    }

    func testAliasExpansionIsBounded() {
        var yaml = "a: &a [x, x, x, x, x, x, x, x, x, x]\n"
        for i in 0..<8 { yaml += "l\(i): &l\(i) [" + Array(repeating: i == 0 ? "*a" : "*l\(i - 1)", count: 10).joined(separator: ", ") + "]\n" }
        XCTAssertNil(StructuredBody.parse(yaml))
    }

    func testExtractsRequestsFromYAMLJSONAndFencedBlocks() throws {
        let request = try XCTUnwrap(ApprovalRequest.extract(from: Self.body))
        XCTAssertEqual(request.fields.count, 3)
        XCTAssertEqual(request.fields.map(\.type), [.radio, .checkbox, .text])
        XCTAssertTrue(request.fields[0].required)
        XCTAssertEqual(request.fields[2].maxLength, 10)
        let json = #"{"needs_input":{"title":"Approve interview plan","fields":[{"id":"market","type":"radio","label":"Market?","options":[{"id":"us","label":"US"},{"id":"uk","label":"UK"}]}]}}"#
        XCTAssertNotNil(ApprovalRequest.extract(from: json))
        XCTAssertNotNil(ApprovalRequest.extract(from: "Please answer:\n```yaml\n\(Self.body)```"))
        XCTAssertNil(ApprovalRequest.extract(from: "needs_input:\n  title: \"x\"\n  fields:\n    - {id: a, type: radio, label: \"q\", options: [{id: o, label: \"one\"}]}\n"))
        XCTAssertNil(ApprovalRequest.extract(from: "plain text"))
    }

    func testValidatesAnswersAndBuildsResponse() throws {
        let request = try XCTUnwrap(ApprovalRequest.extract(from: Self.body))
        XCTAssertEqual(request.validate([:])?.contains("Market"), true)
        XCTAssertEqual(request.validate(["market": .one("us"), "notes": .one(String(repeating: "x", count: 11))])?.hasPrefix("Too long"), true)
        let text = request.response(["market": .one("us"), "channels": .many(["x", "reddit"]), "notes": .one("ok: fine")])
        XCTAssertEqual(text, try fixture("approval-response-golden.yaml"))
        XCTAssertEqual(StructuredBody.parse(text), .map([("approval_response", .map([
            ("title", .string("Approve interview plan")),
            ("answers", .map([("market", .string("us")), ("channels", .seq([.string("x"), .string("reddit")])), ("notes", .string("ok: fine"))])),
        ]))]))
        let pruned = StructuredBody.parse(request.response(["market": .one("uk"), "channels": .many([])]))
        XCTAssertEqual(pruned?["approval_response"]?["answers"], .map([("market", .string("uk"))]))
    }

    func testChecksGraphReplyLimitAfterFormatting() throws {
        let request = try XCTUnwrap(ApprovalRequest(validating: try XCTUnwrap(StructuredBody.parse(
            "title: Details\nfields:\n  - {id: a, type: text, label: A, max_length: 2000}\n  - {id: b, type: text, label: B, max_length: 2000}"))))
        let answers: [String: ApprovalAnswer] = ["a": .one(String(repeating: "x", count: 1990)), "b": .one(String(repeating: "y", count: 1990))]
        XCTAssertNil(request.validate(answers))
        XCTAssertEqual(request.validate(answers, maxReplyLength: 3999)?.contains("3999-character"), true)
        XCTAssertNil(request.validate(["a": .one("short"), "b": .one("short")], maxReplyLength: 3999))
    }

    private func fixture(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/" + name)
        return try String(contentsOf: url, encoding: .utf8)
    }
}
