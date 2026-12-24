import AppKit
import Observation
import SwiftUI

/// A link in the draft, bare or `[label](url)`, or a bare `PLUME-123`, that
/// the sent chat shows as a chip.
nonisolated struct ComposerLink: Equatable {
    /// The whole link as written.
    var range: NSRange
    var target: ReferenceTarget
    /// Nil for a bare issue ID.
    var url: URL?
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
        private var teamKeys: Set<String> = []

        mutating func links(in text: String, base: URL?, teamKeys: Set<String> = []) -> [ComposerLink] {
            if base != self.base || teamKeys != self.teamKeys {
                lines = [:]
                self.base = base
                self.teamKeys = teamKeys
            }
            let ns = text as NSString
            let mayLink = { (text: String) in
                text.contains("://") || text.contains("](") || (!teamKeys.isEmpty && text.contains("-"))
            }
            guard mayLink(text) else {
                lines = [:]
                return []
            }
            let previous = lines
            var kept: [String: [ComposerLink]] = [:]
            var links: [ComposerLink] = []
            ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byLines) { line, range, _, _ in
                guard let line, mayLink(line) else { return }
                let found = kept[line] ?? previous[line] ?? ComposerLink.links(inLine: line, base: base, teamKeys: teamKeys)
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

    private static func links(inLine line: String, base: URL?, teamKeys: Set<String>) -> [ComposerLink] {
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
        let mentions = teamKeys.isEmpty ? [] : MarkdownHighlighter.bareLinearMentionRanges(in: line)
            .filter { teamKeys.contains(LinearIdentifier.teamKey(of: $0.identifier)) }
            .map {
                ComposerLink(range: $0.range, target: .linear(identifier: $0.identifier), destination: $0.identifier)
            }
        return (labeled + bare + mentions).sorted { $0.range.location < $1.range.location }
    }

    static func outsideCode(_ links: [ComposerLink], markup: MentionMarkup) -> [ComposerLink] {
        links.filter { !ComposerCodeRanges.intersectsCode($0.range, codeRanges: markup.codeRanges) }
    }
}

extension ComposerReferenceChip {
    /// `links` as chips. Until its title arrives a chip shows the link's own
    /// text and a placeholder icon, so both change together, and one whose
    /// lookup found nothing stays text. A link being edited stays plain text,
    /// as does one overlapping a reference. `caret` is the selection.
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
        hasNoResult: (ReferenceTarget) -> Bool = { _ in false },
        icon: (ReferenceTarget) -> ReferenceChipIcon?
    ) -> [ComposerReferenceChip] {
        guard !links.isEmpty else { return [] }
        let wash = NSColor(palette.accentWash)
        return links.compactMap { link in
            let range = link.range
            if isBeingEdited(range, selection: caret) { return nil }
            if references.contains(where: { NSIntersectionRange($0.range, range).length > 0 }) { return nil }
            let known = title(link.target)
            let named: String? = if case .artifact(let id) = link.target {
                artifactTitle(id) ?? ArtifactChipTitles.fallback(label: link.label, destination: link.destination)
            } else if let known {
                known
            } else {
                hasNoResult(link.target) ? nil : link.label ?? link.destination
            }
            guard let shown = named.map(ReferenceChipText.collapsedTitle), !shown.isEmpty else { return nil }
            let icon = known.flatMap { _ in icon(link.target) } ?? .placeholder(for: link.target)
            let toolTip: ToolTip = if case .file = link.target {
                ToolTip(target: link.target, directory: directory, url: link.url)
            } else if case .artifact = link.target {
                ToolTip(target: link.target, title: shown, url: link.url)
            } else {
                ToolTip(target: link.target, title: known.map(ReferenceChipText.collapsedTitle), url: link.url)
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
    /// The conversation whose artifact titles the chips show.
    var tabID: UUID?
    private let owner = UUID()
    private var parser = ComposerLink.Parser()
    private var targets: Set<ReferenceTarget> = []
    private var wanting: Task<Void, Never>?
    private var wantedAt = Date.distantPast
    private var observation = 0

    func links(in text: String, directory: String?, teamKeys: Set<String>) -> [ComposerLink] {
        parser.links(in: text, base: directory.map { URL(fileURLWithPath: $0, isDirectory: true) }, teamKeys: teamKeys)
    }

    /// Waits `delay` first, and so the store is never written during a view
    /// update. The caller leaves out a link still being typed.
    func want(_ targets: Set<ReferenceTarget>, after delay: Duration) {
        guard targets != self.targets || isDueForRetry else { return }
        guard !targets.isEmpty else { return release() }
        self.targets = targets
        wantedAt = now()
        let artifactTitles = artifactTitlesRevision
        wanting?.cancel()
        wanting = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            store.want(targets, owner: owner)
            observeTitles()
            // Another owner's lookup may have answered already, which bumps
            // nothing, and a chat may have named an artifact during the delay.
            if targets.contains(where: { store.title(for: $0) != nil || store.hasNoResult(for: $0) })
                || artifactTitlesRevision != artifactTitles {
                onTitlesChange()
            }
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

    /// Nil when no wanted target is an artifact.
    private var artifactTitlesRevision: Int? {
        guard let tabID, targets.contains(where: { if case .artifact = $0 { true } else { false } }) else { return nil }
        return ChatPieceCache.forTab(tabID).artifactTitlesRevision.value
    }

    private func observeTitles() {
        observation += 1
        let current = observation
        withObservationTracking {
            _ = store.revision(for: owner)
            _ = artifactTitlesRevision
            // An icon can change, or a lookup fail, without bumping a revision.
            for target in targets {
                _ = store.icon(for: target)
                _ = store.hasNoResult(for: target)
            }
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
