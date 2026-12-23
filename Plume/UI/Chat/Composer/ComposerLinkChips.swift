import AppKit
import Observation
import SwiftUI

/// A link in the draft, bare or `[label](url)`, to something the sent chat
/// shows as a chip.
nonisolated struct ComposerLink: Equatable {
    /// The whole link as written.
    var range: NSRange
    var target: ReferenceTarget
    var url: URL
    /// Nil for a bare link.
    var label: String?
    var destination: String

    /// Finds links line by line, since no link crosses one, so a backtick in a
    /// fenced block can't pair with a later one and hide the links between.
    /// Code is not excluded across lines: see `outsideCode`.
    struct Parser {
        /// The last parse's lines, so a keystroke parses only the edited one.
        private var lines: [String: [ComposerLink]] = [:]
        private var base: URL?

        mutating func links(in text: String, base: URL?) -> [ComposerLink] {
            if base != self.base {
                lines = [:]
                self.base = base
            }
            let ns = text as NSString
            guard ns.range(of: "://").location != NSNotFound || ns.range(of: "](").location != NSNotFound else {
                lines = [:]
                return []
            }
            let previous = lines
            var kept: [String: [ComposerLink]] = [:]
            var links: [ComposerLink] = []
            ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byLines) { line, range, _, _ in
                guard let line, line.contains("://") || line.contains("](") else { return }
                let found = kept[line] ?? previous[line] ?? ComposerLink.links(inLine: line, base: base)
                kept[line] = found
                links += found.map { link in
                    var link = link
                    link.range.location += range.location
                    return link
                }
            }
            lines = kept
            return links
        }
    }

    private static func links(inLine line: String, base: URL?) -> [ComposerLink] {
        let ns = line as NSString
        func link(_ range: NSRange, label: String?, destination: NSRange) -> ComposerLink? {
            let destination = ns.substring(with: destination)
            guard let url = ReferenceChipText.url(forDestination: destination),
                  let target = ReferenceTarget.classify(url, base: base)
            else { return nil }
            return ComposerLink(range: range, target: target, url: url, label: label, destination: destination)
        }
        let labeled = MarkdownHighlighter.linkRanges(in: line).filter { !$0.isImage }.compactMap {
            link($0.whole, label: ns.substring(with: $0.label), destination: $0.destination)
        }
        let bare = MarkdownHighlighter.bareLinkRanges(in: line).compactMap {
            link($0.range, label: nil, destination: $0.url)
        }
        return (labeled + bare).sorted { $0.range.location < $1.range.location }
    }

    static func outsideCode(_ links: [ComposerLink], markup: MentionMarkup) -> [ComposerLink] {
        links.filter { !ComposerCodeRanges.intersectsCode($0.range, codeRanges: markup.codeRanges) }
    }
}

extension ComposerReferenceChip {
    /// `links` as chips. An artifact is always one; anything else waits for
    /// its title. As with a reference, a link the caret sits inside or just
    /// after stays plain text, as does one overlapping a reference.
    @MainActor
    static func chips(
        for links: [ComposerLink],
        excluding references: [MentionReference] = [],
        caret: NSRange,
        palette: ReferenceChipPalette,
        textTint: NSColor = ThemeChrome.accentNSColor(),
        directory: String? = nil,
        artifactTitle: (String) -> String? = { _ in nil },
        title: (ReferenceTarget) -> String?,
        icon: (ReferenceTarget) -> ReferenceChipIcon?
    ) -> [ComposerReferenceChip] {
        guard !links.isEmpty else { return [] }
        let wash = NSColor(palette.accentWash)
        return links.compactMap { link in
            let range = link.range
            if isBeingTyped(range, caret: caret) { return nil }
            if references.contains(where: { NSIntersectionRange($0.range, range).length > 0 }) { return nil }
            let named: String? = if case .artifact(let id) = link.target {
                artifactTitle(id) ?? ArtifactChipTitles.fallback(label: link.label, destination: link.destination)
            } else {
                title(link.target)
            }
            guard let shown = named.map(ReferenceChipText.collapsedTitle), !shown.isEmpty else { return nil }
            let icon = icon(link.target) ?? .placeholder(for: link.target)
            let toolTip: ToolTip = if case .file = link.target {
                ToolTip(target: link.target, directory: directory, url: link.url)
            } else {
                ToolTip(target: link.target, title: shown, url: link.url)
            }
            return ComposerReferenceChip(
                range: range,
                glyph: icon.glyph,
                tint: icon.tint == .link ? textTint : palette.nsColor(for: icon.tint),
                wash: wash,
                brand: link.target.brand,
                textTint: textTint,
                title: shown,
                toolTip: toolTip
            )
        }
    }
}

/// One composer's links: parses them, tells `ReferenceChipStore` which it
/// shows, and reports when a title arrives.
@MainActor
final class ComposerLinkSource {
    var store: ReferenceChipStore = .shared
    var onTitlesChange: () -> Void = {}
    var now: () -> Date = Date.init
    private let owner = UUID()
    private var parser = ComposerLink.Parser()
    private var targets: Set<ReferenceTarget> = []
    private var wanting: Task<Void, Never>?
    private var wantedAt = Date.distantPast
    private var observation = 0

    func links(in text: String, directory: String?) -> [ComposerLink] {
        parser.links(in: text, base: directory.map { URL(fileURLWithPath: $0, isDirectory: true) })
    }

    /// Waits `delay` first, and so the store is never written during a view
    /// update. The caller leaves out a link still being typed.
    func want(_ targets: Set<ReferenceTarget>, after delay: Duration) {
        guard targets != self.targets || isDueForRetry else { return }
        guard !targets.isEmpty else { return release() }
        self.targets = targets
        wantedAt = now()
        wanting?.cancel()
        wanting = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            store.want(targets, owner: owner)
            observeTitles()
            // Another owner's lookup may have answered already, which bumps nothing.
            if targets.contains(where: { store.title(for: $0) != nil }) { onTitlesChange() }
        }
    }

    /// The store asks about a failed target again only when wanted again.
    private var isDueForRetry: Bool {
        now().timeIntervalSince(wantedAt) >= ReferenceChipStore.retryInterval && targets.contains { target in
            if case .artifact = target { return false }
            return store.title(for: target) == nil
        }
    }

    /// Lets go of everything wanted. The task holds only the store, since the
    /// composer releasing is usually on its way out.
    func release() {
        guard !targets.isEmpty else { return }
        targets = []
        wanting?.cancel()
        observation += 1
        let (store, owner) = (store, owner)
        wanting = Task { store.forget(owner: owner) }
    }

    private func observeTitles() {
        observation += 1
        let current = observation
        withObservationTracking {
            _ = store.revision(for: owner)
            // An icon can change under the same title, which bumps no revision.
            for target in targets { _ = store.icon(for: target) }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, observation == current else { return }
                observeTitles()
                onTitlesChange()
            }
        }
    }

    /// Returns once the latest want has been made and its lookups have
    /// answered. For tests.
    func settled() async {
        await wanting?.value
        await store.settled()
        await Task.yield()
    }
}
