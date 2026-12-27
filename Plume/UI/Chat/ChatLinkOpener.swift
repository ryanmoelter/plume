import AppKit
import os
import SwiftUI

/// What `ChatLinkOpener.open` routes a web link with, so a test can replace it.
struct WebLinkRoutes {
    var settings: AppSettings
    var linearStore: LinearStore
    var issues: IssueTabOpening
    var commandHeld: () -> Bool
    var openInBrowser: @Sendable (URL) -> Void

    static var live: WebLinkRoutes {
        let isFixture = LinearStore.shared.isBrowserFixture
        return WebLinkRoutes(
            settings: .shared,
            linearStore: .shared,
            issues: .shared,
            commandHeld: { NSEvent.modifierFlags.contains(.command) },
            openInBrowser: { url in
                // The Issues fixture's links name no real issue.
                guard !isFixture || url.host?.lowercased() != "linear.app" else {
                    Log.app.info("Not opening a fixture's Linear link: \(url.absoluteString, privacy: .public)")
                    return
                }
                NSWorkspace.shared.open(url)
            }
        )
    }
}

/// Opens a link clicked in rendered markdown.
///
/// Two things make the stock behaviour unreliable here. Agent prose cites
/// files the way it writes them — `[MarkdownView.swift](Plume/UI/Chat/MarkdownView.swift)`
/// — and `AttributedString(markdown:)` hands those to SwiftUI as a URL with
/// no scheme, which `NSWorkspace` refuses outright. And the default action
/// calls `NSWorkspace.open` on the thread the click arrives on, so a cold
/// handler app stalls the UI for as long as Launch Services takes.
enum ChatLinkOpener {
    /// Where a clicked link should resolve to, having been given the
    /// directory the conversation is rooted in.
    enum Target: Equatable {
        /// Hand it to `NSWorkspace` as-is.
        case web(URL)
        /// Reveal a path on disk. Separate from `web` because a path that
        /// does not exist should do nothing rather than bounce off Launch
        /// Services.
        case file(URL)
        /// Nothing safe to do — an unsupported scheme, or a relative path
        /// with no base to resolve it against.
        case unopenable
    }

    /// Schemes worth handing to the system. Anything else — `javascript:`
    /// most of all — is refused: chat content is model output, and this is
    /// the boundary where it becomes an action.
    private static let allowedSchemes: Set<String> = [
        "http", "https", "mailto", "ftp", "ftps",
    ]

    /// Resolves a link's URL against the conversation's working directory.
    ///
    /// `base` is nil when the conversation has no directory of its own, which
    /// is why a relative path can end up `unopenable`.
    static func target(for url: URL, relativeTo base: URL?) -> Target {
        if let scheme = url.scheme?.lowercased(), scheme != "file" {
            guard allowedSchemes.contains(scheme) else { return .unopenable }
            return .web(url)
        }
        guard let resolved = resolvedFileURL(for: url, relativeTo: base) else { return .unopenable }
        return fileTarget(resolved)
    }

    /// The file a `file:` or scheme-less link names, without checking that it
    /// exists. Nil for any other scheme, or a relative path with no base.
    nonisolated static func resolvedFileURL(for url: URL, relativeTo base: URL?) -> URL? {
        if let scheme = url.scheme?.lowercased() {
            return scheme == "file" ? url.standardizedFileURL : nil
        }

        // Scheme-less. Either a path the agent wrote, or a bare host like
        // `example.com` that only a path check can tell apart.
        // A `<…>` target with a space arrives percent-encoded.
        let raw = url.absoluteString
        let decoded = raw.removingPercentEncoding ?? raw
        // A fragment is how a file citation carries a line number
        // (`Foo.swift#L42`). Nothing on disk is named that, so it is dropped
        // before the path is resolved.
        let path = String(decoded.split(separator: "#", maxSplits: 1).first ?? "")
        guard !path.isEmpty else { return nil }

        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        if path.hasPrefix("~") {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        }
        guard let base else { return nil }
        return base.appendingPathComponent(path).standardizedFileURL
    }

    /// A file link resolves only if something is actually there. An agent
    /// cites paths it has not created and paths from another checkout, and
    /// opening those would land the user in a Finder error rather than a
    /// no-op.
    private static func fileTarget(_ url: URL) -> Target {
        guard FileManager.default.fileExists(atPath: url.path) else { return .unopenable }
        return .file(url)
    }

    private nonisolated static let documentExtensions: Set<String> = [
        "html", "htm", "pdf", "md", "txt", "rtf", "doc", "docx",
        "xls", "xlsx", "ppt", "pptx", "csv", "tsv", "png", "jpg", "jpeg",
        "gif", "webp", "heic", "svg", "mp3", "m4a", "wav", "mp4", "mov",
    ]

    nonisolated static func documentURL(for url: URL, relativeTo base: URL?) -> URL? {
        guard let file = resolvedFileURL(for: url, relativeTo: base)?.resolvingSymlinksInPath(),
              documentExtensions.contains(file.pathExtension.lowercased()),
              let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              !FileManager.default.isExecutableFile(atPath: file.path) else { return nil }
        return file
    }

    /// What a link's context menu can do with the file it names.
    struct LinkedFile: Equatable {
        let url: URL
        /// Nil for a file Plume won't hand to another app.
        let document: URL?
    }

    /// Checks the disk, so call it off the main actor.
    nonisolated static func linkedFile(for url: URL, relativeTo base: URL?) -> LinkedFile? {
        guard let file = resolvedFileURL(for: url, relativeTo: base),
              FileManager.default.fileExists(atPath: file.path) else { return nil }
        return LinkedFile(url: file, document: documentURL(for: file, relativeTo: nil))
    }

    /// Selects `file` in Finder, or shows its folder once the file is gone.
    static func reveal(_ file: URL) {
        Task.detached(priority: .userInitiated) {
            let target = revealTarget(for: file)
            if target == file {
                NSWorkspace.shared.activateFileViewerSelecting([file])
            } else {
                // Roots a window at the folder, which never launches a bundle.
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: target.path)
            }
        }
    }

    /// `file`, or its nearest ancestor that exists. Checks the disk.
    nonisolated static func revealTarget(for file: URL) -> URL {
        var target = file
        while !FileManager.default.fileExists(atPath: target.path), target.path != "/" {
            target.deleteLastPathComponent()
        }
        return target
    }

    static func openDocument(_ url: URL) {
        Task.detached(priority: .userInitiated) {
            guard let file = documentURL(for: url, relativeTo: nil) else { return }
            NSWorkspace.shared.open(file)
        }
    }

    /// Whether clicking `url` opens a web tab beside the chat.
    static func opensInWebTab(_ url: URL, commandHeld: Bool = false) -> Bool {
        ArtifactLinkOpening.opensInWebTab(
            url,
            setting: AppSettings.shared.artifactLinkOpening,
            labEnabled: AppSettings.shared.labsWebTabsEnabled,
            commandHeld: commandHeld
        )
    }

    /// Hands the target to the system off the main thread — `NSWorkspace`
    /// blocks its caller while Launch Services starts the handler.
    ///
    /// `directory` is the task's folder, which picks its project's pull
    /// request destination. Nil takes the defaults row's. A pull request
    /// link opens in Plume when that is the destination and a task is on
    /// screen; `allowsPlume` false, or holding ⌘, sends it to the browser.
    /// A Linear issue link follows its own destination the same way.
    /// A markdown, image or video file opens as a tab of that task the same
    /// way, and any other file is revealed in Finder. With the Web tabs lab
    /// on, a claude.ai artifact follows `AppSettings.artifactLinkOpening`,
    /// and ⌘ picks the other destination. `besideTab` is the chat the link
    /// was clicked in, which an artifact's web tab opens beside, and so does
    /// a file whose kind `splitAnchor` sends there.
    @MainActor
    static func open(
        _ target: Target, directory: URL? = nil, allowsPlume: Bool = true, besideTab: UUID? = nil, routes: WebLinkRoutes = .live
    ) {
        switch target {
        case .web(let rawURL):
            let commandHeld = routes.commandHeld()
            if allowsPlume, opensInWebTab(rawURL, commandHeld: commandHeld),
               WebTabOpening.shared.open(rawURL, besideTab: besideTab) {
                return
            }
            let configuration = routes.settings.projectsConfiguration
            let labEnabled = routes.settings.labsReviewEnabled
            let issuesLabEnabled = routes.settings.labsIssuesEnabled
            let routesToPlume = allowsPlume && !commandHeld
            let path = directory?.path
            Task.detached(priority: .userInitiated) {
                // Finding the project root runs git.
                let root = path.flatMap(ProjectRoot.containing)
                let destination = configuration.resolvedPullRequestDestination(forRoot: root, labEnabled: labEnabled)
                if routesToPlume,
                   let reference = PullRequestRouting.reference(for: rawURL, labEnabled: labEnabled, destination: destination),
                   await MainActor.run(body: { PullRequestOpening.shared.open(reference) }) {
                    return
                }
                let issueDestination = configuration.resolvedLinearIssueDestination(forRoot: root, labEnabled: issuesLabEnabled)
                if allowsPlume,
                   await LinearIssueRouting.openInPlume(
                       rawURL, destination: issueDestination, commandHeld: commandHeld,
                       store: routes.linearStore, opening: routes.issues
                   ) {
                    return
                }
                routes.openInBrowser(destination.openingURL(for: rawURL))
            }
        case .file(let url):
            let routesToPlume = allowsPlume && !NSEvent.modifierFlags.contains(.command)
            Task.detached(priority: .userInitiated) { await show(url, asTab: routesToPlume, besideTab: besideTab) }
        case .unopenable:
            break
        }
    }

    /// Shows a file as a tab when `asTab` and one can show it, else selects it
    /// in Finder. Never opens it with another app, so nothing in it can run.
    nonisolated static func show(_ file: URL, asTab: Bool, besideTab: UUID? = nil) async {
        if opensInFileTab(file, routesToPlume: asTab),
           await openFileTab(file, fromChat: besideTab) {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    /// Opens an image the chat shows as a tab of the task on screen, or in the
    /// default image viewer when no tab can show it.
    static func openImage(_ file: URL, besideTab: UUID? = nil) {
        openAsTab(file, commandHeld: false, besideTab: besideTab, otherwise: RemoteMediaOpener.openImage)
    }

    /// Opens a file `SendUserFile` handed the user as a tab when one can show
    /// it. Otherwise, or with ⌘, an image goes to the default image viewer
    /// and anything else to its default app.
    static func openSentFile(_ file: URL, commandHeld: Bool, besideTab: UUID? = nil) {
        openAsTab(file, commandHeld: commandHeld, besideTab: besideTab) { file in
            guard FileManager.default.fileExists(atPath: file.path) else { return }
            if FileTabContent(path: file.path) == .image {
                RemoteMediaOpener.openImage(file)
            } else {
                NSWorkspace.shared.open(file)
            }
        }
    }

    /// `otherwise` runs off the main actor.
    private static func openAsTab(
        _ file: URL, commandHeld: Bool, besideTab: UUID?, otherwise: @escaping @Sendable (URL) -> Void
    ) {
        Task.detached(priority: .userInitiated) {
            if opensInFileTab(file, routesToPlume: !commandHeld),
               await openFileTab(file, fromChat: besideTab) {
                return
            }
            otherwise(file)
        }
    }

    private static func openFileTab(_ file: URL, fromChat chatTabID: UUID?) -> Bool {
        let anchor = splitAnchor(
            for: file,
            chatTabID: chatTabID,
            opensImagesInSplit: AppSettings.shared.opensImageLinksInSplit,
            opensMarkdownInSplit: AppSettings.shared.opensMarkdownLinksInSplit
        )
        return FileTabOpening.shared.open(path: file.path, besideTab: anchor)
    }

    /// The tab a file's new tab opens beside: the chat it was clicked in when
    /// its kind's setting is on, else nil.
    nonisolated static func splitAnchor(
        for file: URL, chatTabID: UUID?, opensImagesInSplit: Bool, opensMarkdownInSplit: Bool
    ) -> UUID? {
        switch FileTabContent(path: file.path) {
        case .image, .video: opensImagesInSplit ? chatTabID : nil
        case .markdown: opensMarkdownInSplit ? chatTabID : nil
        case nil: nil
        }
    }

    /// Checks the disk, so call it off the main actor.
    nonisolated static func opensInFileTab(_ url: URL, routesToPlume: Bool) -> Bool {
        routesToPlume && FileTabContent.opensAsTab(path: url.path)
    }
}

private struct ChatLinkDirectoryKey: EnvironmentKey {
    static let defaultValue: URL? = nil
}

private struct ChatLinkTabIDKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    /// The directory a clicked link's relative path resolves against. Read by
    /// the custom list, which has to rebuild the handler for each hosted row.
    var chatLinkDirectory: URL? {
        get { self[ChatLinkDirectoryKey.self] }
        set { self[ChatLinkDirectoryKey.self] = newValue }
    }

    /// The chat tab a clicked link came from, which a new tab may open beside.
    var chatLinkTabID: UUID? {
        get { self[ChatLinkTabIDKey.self] }
        set { self[ChatLinkTabIDKey.self] = newValue }
    }
}

extension View {
    /// Routes markdown links through `ChatLinkOpener`, resolving relative
    /// paths against `directory`. `tabID` is the chat the links are in.
    func chatLinkHandling(directory: URL?, tabID: UUID? = nil) -> some View {
        environment(\.chatLinkDirectory, directory)
            .environment(\.chatLinkTabID, tabID)
            .environment(\.openURL, OpenURLAction { url in
                // A control-click's mouse-up can reach a link before its menu is up.
                if NSApp.currentEvent?.isControlClick == true { return .handled }
                ChatLinkOpener.open(
                    ChatLinkOpener.target(for: url, relativeTo: directory), directory: directory, besideTab: tabID
                )
                return .handled
            })
    }
}
