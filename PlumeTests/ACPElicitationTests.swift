import Foundation
import Testing

@testable import Plume

@MainActor
struct ACPElicitationTests {
    @Test func initializeParamsAdvertisesElicitationFormCapability() {
        let params = ACPRPC.initializeParams(clientVersion: "1.2.3")
        #expect(params["clientCapabilities"]?["elicitation"]?["form"] == .object([:]))
    }

    @Test func decodesSingleMultiFreeFormCompanionOtherAndSortsKeys() throws {
        let params: JSONValue = .object([
            "sessionId": .string("sess_1"),
            "toolCallId": .string("call_q"),
            "mode": .string("form"),
            "message": .string("The agent has questions."),
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "beta": .object([
                        "type": .string("string"),
                        "title": .string("Beta note")
                    ]),
                    "q10": .object([
                        "type": .string("string"),
                        "description": .string("Tenth question")
                    ]),
                    "q2": .object([
                        "type": .string("array"),
                        "title": .string("Checks"),
                        "description": .string("Which checks should run?"),
                        "items": .object([
                            "anyOf": .array([
                                .object(["const": .string("x"), "title": .string("Choice X")]),
                                .object(["const": .string("y"), "title": .string("Choice Y")])
                            ])
                        ])
                    ]),
                    "q2_other": .object([
                        "type": .string("string"),
                        "description": .string("Optional free-form answer to: Which checks should run?")
                    ]),
                    "q1": .object([
                        "type": .string("string"),
                        "title": .string("Approach"),
                        "description": .string("Which approach should I take?"),
                        "oneOf": .array([
                            .object(["const": .string("opt_a"), "title": .string("Option A")]),
                            .object(["const": .string("opt_b"), "title": .string("Option B")])
                        ])
                    ]),
                    "q1_other": .object([
                        "type": .string("string"),
                        "description": .string("Optional free-form answer to: Which approach should I take?")
                    ]),
                    "q3_other": .object([
                        "type": .string("string"),
                        "description": .string("Standalone free-form answer")
                    ]),
                    "alpha": .object([
                        "type": .string("string"),
                        "title": .string("Alpha note")
                    ])
                ]),
                "required": .array([.string("q1")])
            ])
        ])

        let form = try #require(ACPRPC.ElicitationForm(params: params))
        #expect(form.toolCallID == "call_q")
        #expect(form.message == "The agent has questions.")

        // qN sorted numerically (q1, q2, q10), then non-qN sorted alphabetically (alpha, beta, q3_other).
        #expect(form.fields.map(\.key) == ["q1", "q2", "q10", "alpha", "beta", "q3_other"])
        #expect(form.fields[0].otherKey == "q1_other")
        #expect(form.fields[0].isRequired)
        #expect(!form.fields[0].question.multiSelect)
        #expect(form.fields[0].question.header == "Approach")
        #expect(form.fields[0].question.question == "Which approach should I take?")
        #expect(form.fields[0].question.options.map(\.label) == ["Option A", "Option B"])

        #expect(form.fields[1].otherKey == "q2_other")
        #expect(!form.fields[1].isRequired)
        #expect(form.fields[1].question.multiSelect)
        #expect(form.fields[1].question.options.map(\.label) == ["Choice X", "Choice Y"])

        #expect(form.fields[2].otherKey == nil)
        #expect(form.fields[2].question.options.isEmpty)

        // Standalone q3_other (with no matching q3) stays as its own free-form question.
        #expect(form.fields[5].key == "q3_other")
        #expect(form.fields[5].question.question == "Standalone free-form answer")
        #expect(form.fields[5].question.options.isEmpty)
    }

    @Test func returnsNilForMalformedOrEmptySchemas() {
        #expect(ACPRPC.ElicitationForm(params: .object([:])) == nil)
        #expect(ACPRPC.ElicitationForm(params: .object([
            "mode": .string("url"),
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object(["q1": .object(["type": .string("string")])])
            ])
        ])) == nil)
        #expect(ACPRPC.ElicitationForm(params: .object([
            "requestedSchema": .object(["type": .string("string")])
        ])) == nil)
        #expect(ACPRPC.ElicitationForm(params: .object([
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object([:])
            ])
        ])) == nil)
        #expect(ACPRPC.ElicitationForm(params: .object([
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "q1": .object(["type": .string("array")]),
                    "q2": .object(["type": .string("boolean")])
                ])
            ])
        ])) == nil)
    }

    @Test func encodesSingleSelectMultiSelectCommasOtherAndFreeFormAnswers() throws {
        let params: JSONValue = .object([
            "mode": .string("form"),
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "q1": .object([
                        "type": .string("string"),
                        "description": .string("Single with other"),
                        "oneOf": .array([
                            .object(["const": .string("opt_a"), "title": .string("Option A")]),
                            .object(["const": .string("opt_b"), "title": .string("Option B")])
                        ])
                    ]),
                    "q1_other": .object(["type": .string("string")]),
                    "q2": .object([
                        "type": .string("string"),
                        "description": .string("Single without other"),
                        "oneOf": .array([
                            .object(["const": .string("fast"), "title": .string("Fast")]),
                            .object(["const": .string("safe"), "title": .string("Safe")])
                        ])
                    ]),
                    "q3": .object([
                        "type": .string("array"),
                        "description": .string("Multi with comma and other"),
                        "items": .object([
                            "anyOf": .array([
                                .object(["const": .string("pair"), "title": .string("One, Two")]),
                                .object(["const": .string("three"), "title": .string("Three")])
                            ])
                        ])
                    ]),
                    "q3_other": .object(["type": .string("string")]),
                    "q4": .object([
                        "type": .string("array"),
                        "description": .string("Multi without other"),
                        "items": .object([
                            "anyOf": .array([
                                .object(["const": .string("x"), "title": .string("Choice X")])
                            ])
                        ])
                    ]),
                    "q5": .object([
                        "type": .string("string"),
                        "description": .string("Free text")
                    ])
                ])
            ])
        ])

        let form = try #require(ACPRPC.ElicitationForm(params: params))

        // Known option labels map to const values.
        let standard = form.encodeAnswers([
            "Single with other": "Option A",
            "Single without other": "safe",
            "Multi with comma and other": "One, Two, Three",
            "Multi without other": "Choice X",
            "Free text": "Hello world"
        ])
        #expect(standard["q1"] == .string("opt_a"))
        #expect(standard["q1_other"] == nil)
        #expect(standard["q2"] == .string("safe"))
        #expect(standard["q3"] == .array([.string("pair"), .string("three")]))
        #expect(standard["q3_other"] == nil)
        #expect(standard["q4"] == .array([.string("x")]))
        #expect(standard["q5"] == .string("Hello world"))

        // Custom "Other" text routes to *_other (without sending invalid oneOf const for q1).
        let custom = form.encodeAnswers([
            "Single with other": "Custom approach",
            "Single without other": "Balanced",
            "Multi with comma and other": "One, Two, My custom check",
            "Multi without other": "Choice X, Extra check"
        ])
        #expect(custom["q1"] == nil)
        #expect(custom["q1_other"] == .string("Custom approach"))
        #expect(custom["q2"] == .string("Balanced"))
        #expect(custom["q3"] == .array([.string("pair")]))
        #expect(custom["q3_other"] == .string("My custom check"))
        #expect(custom["q4"] == .array([.string("x"), .string("Extra check")]))

        // Multi-select with ONLY custom text omits q3 array entirely.
        let customOnly = form.encodeAnswers([
            "Multi with comma and other": "Only custom"
        ])
        #expect(customOnly["q3"] == nil)
        #expect(customOnly["q3_other"] == .string("Only custom"))

        // Accept / decline / cancel envelopes.
        #expect(ACPRPC.elicitationAcceptResult(content: ["q1": .string("opt_a")]) == .object([
            "action": .string("accept"),
            "content": .object(["q1": .string("opt_a")])
        ]))
        #expect(ACPRPC.elicitationDeclineResult(cancelled: false) == .object([
            "action": .string("decline")
        ]))
        #expect(ACPRPC.elicitationDeclineResult(cancelled: true) == .object([
            "action": .string("cancel")
        ]))
    }

    @Test func disambiguatesDuplicateQuestionTextsAndOptionTitles() throws {
        let params: JSONValue = .object([
            "mode": .string("form"),
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "q1": .object([
                        "type": .string("string"),
                        "title": .string("Frontend"),
                        "description": .string("Which tool?"),
                        "oneOf": .array([
                            .object(["const": .string("a"), "title": .string("Fast")]),
                            .object(["const": .string("b"), "title": .string("Fast")])
                        ])
                    ]),
                    "q2": .object([
                        "type": .string("array"),
                        "title": .string("Backend"),
                        "description": .string("Which tool?"),
                        "items": .object([
                            "anyOf": .array([
                                .object(["const": .string("x"), "title": .string("Check")]),
                                .object(["const": .string("y"), "title": .string("Check")])
                            ])
                        ])
                    ]),
                    "q3": .object([
                        "type": .string("string"),
                        "description": .string("Pick one")
                    ]),
                    "q4": .object([
                        "type": .string("string"),
                        "description": .string("Pick one")
                    ])
                ])
            ])
        ])

        let form = try #require(ACPRPC.ElicitationForm(params: params))
        #expect(form.fields.map(\.question.question) == [
            "Frontend: Which tool?",
            "Backend: Which tool?",
            "Pick one (q3)",
            "Pick one (q4)"
        ])
        #expect(form.fields[0].question.options.map(\.label) == ["Fast (a)", "Fast (b)"])
        #expect(form.fields[1].question.options.map(\.label) == ["Check (x)", "Check (y)"])

        let encoded = form.encodeAnswers([
            "Frontend: Which tool?": "Fast (b)",
            "Backend: Which tool?": "Check (x), Check (y)",
            "Pick one (q3)": "three",
            "Pick one (q4)": "four"
        ])
        #expect(encoded["q1"] == .string("b"))
        #expect(encoded["q2"] == .array([.string("x"), .string("y")]))
        #expect(encoded["q3"] == .string("three"))
        #expect(encoded["q4"] == .string("four"))
    }

    @Test func rejectsUnsupportedRequiredFieldAndDoesNotSwallowUnpairedOtherFields() throws {
        // Unsupported required field returns nil.
        let unsupportedRequired: JSONValue = .object([
            "mode": .string("form"),
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "q1": .object(["type": .string("string"), "description": .string("Note")]),
                    "flag": .object(["type": .string("boolean"), "description": .string("Confirm?")])
                ]),
                "required": .array([.string("flag")])
            ])
        ])
        #expect(ACPRPC.ElicitationForm(params: unsupportedRequired) == nil)

        // Companion `<base>_other` is only paired for single/multi-select with string `_other`.
        let unpairedOther: JSONValue = .object([
            "mode": .string("form"),
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "q1": .object(["type": .string("string"), "description": .string("Free text")]),
                    "q1_other": .object(["type": .string("string"), "description": .string("Separate note")]),
                    "q2": .object(["type": .string("boolean")]),
                    "q2_other": .object(["type": .string("string"), "description": .string("Survives unsupported base")]),
                    "q3": .object([
                        "type": .string("string"),
                        "description": .string("Single"),
                        "oneOf": .array([.object(["const": .string("a"), "title": .string("Option A")])])
                    ]),
                    "q3_other": .object(["type": .string("integer")])
                ])
            ])
        ])
        let form = try #require(ACPRPC.ElicitationForm(params: unpairedOther))
        #expect(form.fields.map(\.key) == ["q1", "q3", "q1_other", "q2_other"])
        #expect(form.fields.allSatisfy { $0.otherKey == nil })
    }
}
