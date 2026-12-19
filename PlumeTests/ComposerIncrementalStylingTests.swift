import AppKit
import SwiftUI
import Testing
@testable import Plume

/// Restyling only the lines an edit touched leaves the storage exactly as a
/// full restyle of the same text would, across random edits to random
/// markdown: fences opening and closing, lists gaining and losing text
/// neighbors, chips, a recognized command and an active mention, and the
/// line separators that end a line but not a paragraph.
@MainActor
struct ComposerIncrementalStylingTests {
    private static let fragments = [
        "# Heading", "plain text", "**bold** and _it_", "`code`", "[link](url)", "- item", "  - nested",
        "1. one", "- [ ] task", "- [x] done", "> quote", "> > deeper", "```", "```swift", "let x = 1",
        "---", "", "@ref", "@\"My Notes.md\"", "/help", "~~gone~~", "\t", " ", "\n", "\n\n", "x",
        "\u{2028}", "- a\u{2028}- b", "\u{85}", "\r", "\r\n",
    ]

    @Test(arguments: 0..<24)
    func incrementalRestyleMatchesFullRestyle(seed: Int) {
        var random = SeededGenerator(seed: UInt64(seed))
        var text = (0..<Int.random(in: 4...30, using: &random))
            .map { _ in Self.fragments.randomElement(using: &random)! }
            .joined(separator: "\n")
        let storage = NSTextStorage(string: text)
        var snapshot = style(storage, text: text, random: &random, after: nil, unchanged: nil)
        var partialRestyles = 0

        for step in 0..<40 {
            let ns = text as NSString
            let location = Int.random(in: 0...ns.length, using: &random)
            let length = Int.random(in: 0...min(6, ns.length - location), using: &random)
            let replacement = Bool.random(using: &random) ? Self.fragments.randomElement(using: &random)! : ""
            let range = Self.composedCharacterRange(NSRange(location: location, length: length), in: ns)
            storage.replaceCharacters(in: range, with: replacement)
            var unchanged = MarkdownComposerStyler.UnchangedEnds.all
            unchanged.exclude(NSRange(location: range.location, length: (replacement as NSString).length), length: storage.length)
            text = storage.string

            var full = random
            snapshot = style(storage, text: text, random: &random, after: snapshot, unchanged: unchanged)
            let expected = NSTextStorage(string: text)
            style(expected, text: text, random: &full, after: nil, unchanged: nil)
            #expect(storage.isEqual(to: expected), "seed \(seed), step \(step): \(text.debugDescription)")
            if !storage.isEqual(to: expected) { return }
            if (snapshot?.restyled?.length ?? 0) < storage.length { partialRestyles += 1 }
        }
        #expect(partialRestyles > 0)
    }

    @Test(arguments: ["\u{2028}", "\u{85}"])
    func anEditBeforeALineSeparatorRestylesTheWholeParagraph(separator: String) {
        let text = "- a\(separator)- b\nc"
        let storage = NSTextStorage(string: text)
        var random = SeededGenerator(seed: 0)
        let first = style(storage, text: text, random: &random, after: nil, unchanged: nil, mentions: false)
        storage.replaceCharacters(in: NSRange(location: 3, length: 0), with: "x")
        var unchanged = MarkdownComposerStyler.UnchangedEnds.all
        unchanged.exclude(NSRange(location: 3, length: 1), length: storage.length)

        style(storage, text: storage.string, random: &random, after: first, unchanged: unchanged, mentions: false)

        let expected = NSTextStorage(string: storage.string)
        style(expected, text: storage.string, random: &random, after: nil, unchanged: nil, mentions: false)
        #expect(storage.isEqual(to: expected))
    }

    @Test func anEditBelowAChipLeavesTheChipsLineAlone() throws {
        let text = "See @ref here\nsecond\nthird"
        let storage = NSTextStorage(string: text)
        var random = SeededGenerator(seed: 0)
        let first = style(storage, text: text, random: &random, after: nil, unchanged: nil, mentions: false)
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "x")
        var unchanged = MarkdownComposerStyler.UnchangedEnds.all
        unchanged.exclude(NSRange(location: storage.length - 1, length: 1), length: storage.length)

        let second = try #require(style(storage, text: storage.string, random: &random, after: first, unchanged: unchanged, mentions: false))

        let restyled = try #require(second.restyled)
        #expect(restyled.location == (text as NSString).range(of: "third").location)
    }

    @Test func skillTintsFollowExactTokensAndTheirOwnCatalog() {
        let text = "/help 🛠️ $review\t$review\n$build $help /review $review, $reviewer x$review $Review $$review"
        let storage = NSTextStorage(string: text)
        MarkdownComposerStyler.style(
            storage, text: text, fontSize: 13,
            recognizedSlashCommandNames: ["help"],
            recognizedSkillNames: ["review", "build"],
            accent: .systemOrange
        )

        let ns = text as NSString
        let expected = ["/help", "$review\t$review", "$build"].map { ns.range(of: $0) }
        var tinted = IndexSet()
        storage.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if value as? NSColor == .systemOrange {
                tinted.insert(integersIn: range.location..<NSMaxRange(range))
            }
        }
        var expectedTinted = IndexSet()
        for range in expected {
            expectedTinted.insert(integersIn: range.location..<NSMaxRange(range))
        }
        expectedTinted.remove(ns.range(of: "\t").location)
        #expect(tinted == expectedTinted)
    }

    @Test func skillTintsUpdateAfterAnEditAndCatalogChange() throws {
        let text = "first\n$build\nuntouched\n$reviewer"
        let storage = NSTextStorage(string: text)
        let first = MarkdownComposerStyler.style(
            storage, text: text, fontSize: 13, recognizedSkillNames: ["build", "review"], accent: .systemOrange
        )
        let deleted = (text as NSString).range(of: "er", options: .backwards)
        storage.replaceCharacters(in: deleted, with: "")
        var unchanged = MarkdownComposerStyler.UnchangedEnds.all
        unchanged.exclude(NSRange(location: deleted.location, length: 0), length: storage.length)
        let second = try #require(MarkdownComposerStyler.style(
            storage, text: storage.string, fontSize: 13, recognizedSkillNames: ["build", "review"], accent: .systemOrange,
            after: first, unchanged: unchanged
        ))
        let ns = storage.string as NSString
        let review = ns.range(of: "$review")
        let build = ns.range(of: "$build")
        #expect(second.restyled == review)
        #expect(storage.attribute(.foregroundColor, at: review.location, effectiveRange: nil) as? NSColor == .systemOrange)

        let third = try #require(MarkdownComposerStyler.style(
            storage, text: storage.string, fontSize: 13, recognizedSkillNames: ["review"], accent: .systemOrange,
            after: second, unchanged: .all
        ))
        #expect(third.restyled?.location == build.location)
        #expect(storage.attribute(.foregroundColor, at: build.location, effectiveRange: nil) as? NSColor == .labelColor)
        #expect(storage.attribute(.foregroundColor, at: review.location, effectiveRange: nil) as? NSColor == .systemOrange)

        let shell = NSTextStorage(attributedString: storage)
        MarkdownComposerStyler.style(
            shell, text: shell.string, fontSize: 13, recognizedSkillNames: ["review"], isCommandMode: true,
            accent: .systemOrange, after: third, unchanged: .all
        )
        #expect(shell.attribute(.foregroundColor, at: review.location, effectiveRange: nil) as? NSColor == .labelColor)

        let insertion = NSRange(location: NSMaxRange(review), length: 0)
        storage.replaceCharacters(in: insertion, with: "er")
        unchanged = .all
        unchanged.exclude(NSRange(location: insertion.location, length: 2), length: storage.length)
        MarkdownComposerStyler.style(
            storage, text: storage.string, fontSize: 13, recognizedSkillNames: ["review"], accent: .systemOrange,
            after: third, unchanged: unchanged
        )
        #expect(storage.attribute(.foregroundColor, at: review.location, effectiveRange: nil) as? NSColor == .labelColor)
    }

    @Test(arguments: ApplyChange.allCases)
    func applyWithTheSameTextMatchesAFullRestyle(change: ApplyChange) throws {
        let text = "# Title\n- item **bold**\n```\ncode\n```\n/help and @fo and @PLUME-1 and $review"
        let ns = text as NSString
        func coordinator() -> MarkdownComposerTextView.Coordinator {
            MarkdownComposerTextView.Coordinator(text: .constant(text), isFocused: .constant(false), onSend: {}, placeholder: "", onTextChange: { _ in })
        }
        func applyChange(to coordinator: MarkdownComposerTextView.Coordinator) {
            switch change {
            case .mention: coordinator.activeMention = ns.range(of: "@fo")
            case .skills: coordinator.recognizedSkillNames = ["review"]
            case .commands: coordinator.recognizedSlashCommandNames = ["help"]
            case .references: coordinator.referenceResolver = Self.referenceResolver()
            }
            coordinator.referencePalette = Self.palette
        }
        let incremental = coordinator()
        let view = ComposerNSTextView()
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        incremental.apply(text: text, fontSize: 13, to: view)
        applyChange(to: incremental)
        incremental.apply(text: text, fontSize: 13, to: view)

        let full = coordinator()
        applyChange(to: full)
        let expected = ComposerNSTextView()
        expected.frame = view.frame
        full.apply(text: text, fontSize: 13, to: expected)

        let storage = try #require(view.textStorage)
        let expectedStorage = try #require(expected.textStorage)
        for location in 0..<ns.length {
            #expect(
                Self.drawn(storage, at: location) == Self.drawn(expectedStorage, at: location),
                "at \(location) (\(ns.substring(with: NSRange(location: location, length: 1)).debugDescription))"
            )
        }
    }

    enum ApplyChange: CaseIterable {
        case mention, commands, skills, references
    }

    private static let palette = ReferenceChipPalette(
        colors: Palette(colorScheme: .dark, definitions: nil),
        colorScheme: .dark,
        linearStrategy: .themePalette
    )

    private static func referenceResolver() -> ComposerReferenceResolver {
        let resolver = MentionResolver(dependencies: .init(
            linearIssue: { _ in nil },
            lookUpLinear: { _ in },
            pullRequest: { _, _ in nil },
            fileIsDirectory: { _ in nil },
            homeDirectory: "/home"
        ))
        let tabID = UUID()
        resolver.remember(
            ResolvedMention(target: "https://linear.app/p/issue/PLUME-1", title: "Add chips", state: .linear(.started, progress: .half, colorHex: "#f2c94c")),
            for: .linear(identifier: "PLUME-1"),
            tabID: tabID
        )
        return ComposerReferenceResolver(tabID: tabID, directory: nil, resolver: resolver)
    }

    /// The attributes at `location` as drawn in light mode, since a dynamic
    /// color is a new object, never equal to another, on every call.
    /// Every attribute at `location`, with colors resolved in aqua: a dynamic
    /// `NSColor` never equals another instance with the same provider.
    private static func drawn(_ storage: NSTextStorage, at location: Int) -> [String: String] {
        var drawn: [String: String] = [:]
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            for (key, value) in storage.attributes(at: location, effectiveRange: nil) {
                drawn[key.rawValue] = switch value {
                case let color as NSColor:
                    color.usingColorSpace(.sRGB).map { "\($0.redComponent) \($0.greenComponent) \($0.blueComponent) \($0.alphaComponent)" } ?? "\(color)"
                case let font as NSFont: "\(font.fontName) \(font.pointSize)"
                default: "\(value)"
                }
            }
        }
        return drawn
    }

    @discardableResult
    private func style(
        _ storage: NSTextStorage,
        text: String,
        random: inout SeededGenerator,
        after previous: MarkdownComposerStyler.Snapshot?,
        unchanged: MarkdownComposerStyler.UnchangedEnds?,
        mentions: Bool = true
    ) -> MarkdownComposerStyler.Snapshot? {
        let ns = text as NSString
        let mentionLocation = Int.random(in: 0...ns.length, using: &random)
        let mention = mentions && Bool.random(using: &random)
            ? Self.composedCharacterRange(NSRange(location: mentionLocation, length: min(3, ns.length - mentionLocation)), in: ns)
            : nil
        return MarkdownComposerStyler.style(
            storage,
            text: text,
            fontSize: 13,
            recognizedSlashCommandNames: ["help"],
            accent: .systemOrange,
            references: Self.chips(in: ns),
            activeMention: mention,
            after: previous,
            unchanged: unchanged
        )
    }

    private static func chips(in ns: NSString) -> [ComposerReferenceChip] {
        let pattern = try! NSRegularExpression(pattern: "@(\"[^\"\\n]*\"|\\w+)")
        return pattern.matches(in: ns as String, range: NSRange(location: 0, length: ns.length)).map { match in
            // A fresh dynamic color each restyle, the way the composer's
            // theme accent arrives.
            ComposerReferenceChip(
                range: match.range,
                glyph: .symbol("circle"),
                tint: NSColor(name: nil) { _ in .red },
                wash: NSColor(name: nil) { _ in .clear },
                brand: match.range.location.isMultiple(of: 3) ? .linear : nil,
                textTint: NSColor(name: nil) { _ in .linkColor },
                title: match.range.location.isMultiple(of: 2) ? "Title" : nil
            )
        }
    }

    private static func composedCharacterRange(_ range: NSRange, in ns: NSString) -> NSRange {
        guard ns.length > 0 else { return range }
        return range.length > 0 || range.location < ns.length
            ? ns.rangeOfComposedCharacterSequences(for: range)
            : range
    }
}

/// SplitMix64, so a failing seed reproduces.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE5_E9B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
