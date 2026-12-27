import Foundation
import SwiftData
import Testing
import UniformTypeIdentifiers

@testable import Plume

/// What a file tab stores and how it shows its file: markdown in the editor,
/// images and videos in the media view, which never has unsaved changes.
@MainActor
@Suite(.hangGuard)
struct FileTabTests {
    private let context: ModelContext

    init() throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        context = ModelContext(container)
    }

    /// Stores written while the tab held only markdown have this value.
    @Test func theStoredKindStaysMarkdown() {
        #expect(TabKind.file.rawValue == "markdown")
    }

    @Test func aTabStoredAsMarkdownOpensInTheMarkdownEditor() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = TaskStore.addTab(to: task, kind: .terminal, in: context)
        tab.kindRaw = "markdown"
        tab.markdownPath = "/tmp/docs/README.md"
        try context.save()

        let id = tab.id
        let stored = try #require(try ModelContext(context.container).fetch(FetchDescriptor<TaskTab>()).first { $0.id == id })
        #expect(stored.kind == .file)
        #expect(stored.fileContent == .markdown)
        #expect(stored.displayTitle == "README.md")
    }

    @Test(arguments: [
        ("/a/README.md", FileTabContent.markdown), ("/a/notes.MKD", .markdown),
        ("/a/shot.png", .image), ("/a/Shot.JPEG", .image), ("/a/loop.gif", .image), ("/a/logo.svg", .image), ("/a/p.avif", .image),
        ("/a/p.jpe", .image), ("/a/p.jfif", .image), ("/a/p.hif", .image), ("/a/p.dib", .image), ("/a/demo.qt", .video),
        ("/a/demo.mp4", .video), ("/a/demo.MOV", .video), ("/a/demo.m4v", .video),
    ])
    func theExtensionPicksTheContent(path: String, content: FileTabContent) {
        #expect(FileTabContent(path: path) == content)
        #expect(FileTabContent.shown(for: path) == content)
    }

    @Test(arguments: ["/a/demo.webm", "/a/notes.txt", "/a/png", "/a/.png", "/a/main.swift", "/a/logo.svgz", "/a/demo.mpg4"])
    func otherFilesOpenNoTabButAnOpenOneKeepsTheEditor(path: String) {
        #expect(FileTabContent(path: path) == nil)
        #expect(FileTabContent.shown(for: path) == .markdown)
    }

    /// Each shares its type with an extension the panel allows.
    @Test func theOpenPanelRefusesMediaNoTabShows() {
        func refuses(_ name: String) -> Bool {
            FileTabPanelFilter.refuses("/a/\(name)", type: UTType(filenameExtension: (name as NSString).pathExtension))
        }
        #expect(["logo.svgz", "demo.mpg4"].allSatisfy(refuses))
        #expect(!["shot.JPE", "demo.qt", "notes.md", "notes.txt", "main.swift", "folder"].contains(where: refuses))
        #expect(!FileTabPanelFilter.refuses("/a/folder.png", type: .folder))
    }

    @Test func shellCompletionOffersEveryFileATabOpens() throws {
        let completion = try #require(ShellIntegration.commands.first { $0.name == "open" }).completion
        let alternatives = try #require(completion.firstMatch(of: /\*\.\(([^)]*)\)/)).1.split(separator: "|").map(String.init)
        #expect(Set(alternatives) == Set(FileTabContent.allCases.flatMap(\.extensions)))
    }

    @Test func noExtensionHasTwoContents() {
        let all = FileTabContent.allCases.flatMap(\.extensions)
        #expect(Set(all).count == all.count)
    }

    @Test func openingTheSameImageTwiceSelectsTheOneTab() {
        let task = TaskStore.createTask(in: context, siblings: [])
        let first = TaskStore.openFileTab(path: "/tmp/shot.png", in: task, context: context)
        let video = TaskStore.openFileTab(path: "/tmp/demo.mov", in: task, context: context)

        let again = TaskStore.openFileTab(path: "/tmp/x/../shot.png", in: task, context: context)

        #expect(again.id == first.id)
        #expect(first.fileContent == .image)
        #expect(video.fileContent == .video)
        #expect(task.selectedTabID == first.id)
    }

    @Test func openingBesideAnUnsplitChatSplitsRightAndKeepsTheChatShown() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = try #require(task.orderedTabs.first)

        let shot = TaskStore.openFileTab(path: "/tmp/shot.png", in: task, besideTab: chat.id, context: context)
        let next = TaskStore.openFileTab(path: "/tmp/next.png", in: task, besideTab: chat.id, context: context)

        #expect(task.paneCount == 2)
        #expect(chat.paneIndex == 0)
        #expect(shot.paneIndex == 1 && next.paneIndex == 1)
        #expect(shot.markdownPath == "/tmp/shot.png")
        #expect(task.paneSelectedTabIDs == [chat.id, next.id])
        #expect(task.selectedTabID == next.id)
    }

    @Test func openingBesideAChatInASplitTaskUsesTheOtherPane() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = try #require(task.orderedTabs.first)
        let terminal = TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.openInSplit(chat, side: .right, in: task)
        TaskStore.selectTab(terminal, in: task)

        let shot = TaskStore.openFileTab(path: "/tmp/shot.png", in: task, besideTab: chat.id, context: context)

        #expect(task.paneCount == 2)
        #expect(chat.paneIndex == 1)
        #expect(shot.paneIndex == 0)
        #expect(task.selectedTabID == shot.id)
    }

    @Test func aFileAlreadyOpenStaysInItsPane() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = try #require(task.orderedTabs.first)
        let open = TaskStore.openFileTab(path: "/tmp/shot.png", in: task, context: context)
        TaskStore.selectTab(chat, in: task)

        let again = TaskStore.openFileTab(path: "/tmp/shot.png", in: task, besideTab: chat.id, context: context)

        #expect(again.id == open.id)
        #expect(!task.isSplit)
        #expect(task.selectedTabID == open.id)
    }

    @Test func aLinkClickedInAnotherTasksChatOpensNothing() throws {
        let clicked = TaskStore.createTask(in: context, siblings: [])
        let shown = TaskStore.createTask(in: context, siblings: [clicked])
        let chat = try #require(clicked.orderedTabs.first)

        let tab = TaskStore.openLinkedFileTab(path: "/tmp/shot.png", in: shown, besideTab: chat.id, context: context)

        #expect(tab == nil)
        #expect(!shown.isSplit)
        #expect(shown.orderedTabs.count == 1)

        TaskStore.openLinkedFileTab(path: "/tmp/shot.png", in: clicked, besideTab: chat.id, context: context)
        #expect(clicked.isSplit)
    }

    @Test func aMediaTabHasNothingToSaveAndClosesUnasked() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = TaskStore.openFileTab(path: "/tmp/\(UUID()).png", in: task, context: context)
        _ = FileMediaStore.shared.document(for: tab.id, path: tab.markdownPath ?? "")

        FileTabActions.save(tab)
        #expect(MarkdownDocumentStore.shared.existingDocument(for: tab.id) == nil)
        TaskStore.closeTab(tab, in: context)
        #expect(FileMediaStore.shared.existingDocument(for: tab.id) == nil)
    }

    @Test func aLinkToAFileATabOpensStaysInPlumeUnlessItIsMissingOrSentOut() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "FileTabTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let names = ["notes.md", "shot.png", "loop.gif", "demo.mov", "main.swift", "clip.webm"]
        for name in names { try Data("x".utf8).write(to: directory.appending(path: name)) }

        let opened = names.filter { ChatLinkOpener.opensInFileTab(directory.appending(path: $0), routesToPlume: true) }
        #expect(opened == ["notes.md", "shot.png", "loop.gif", "demo.mov"])
        #expect(!ChatLinkOpener.opensInFileTab(directory.appending(path: "shot.png"), routesToPlume: false))
        #expect(!ChatLinkOpener.opensInFileTab(directory.appending(path: "missing.png"), routesToPlume: true))
    }

    @Test(arguments: ["shot.png", "demo.mov", "notes.md", "main.swift"], [false, true])
    func aFileSplitsBesideItsChatWhileItsKindsSettingIsOn(name: String, on: Bool) {
        let chat = UUID()
        let file = URL(fileURLWithPath: "/tmp/\(name)")
        func anchor(images: Bool, markdown: Bool, chatTabID: UUID? = chat) -> UUID? {
            ChatLinkOpener.splitAnchor(
                for: file, chatTabID: chatTabID, opensImagesInSplit: images, opensMarkdownInSplit: markdown
            )
        }
        let isMedia = name == "shot.png" || name == "demo.mov"
        #expect(anchor(images: on, markdown: !on) == ((isMedia && on) || (name == "notes.md" && !on) ? chat : nil))
        #expect(anchor(images: true, markdown: true, chatTabID: nil) == nil)
    }

    @Test(arguments: [false, true])
    func linksSplitUntilTurnedOffAndTheChoicePersists(markdown: Bool) throws {
        let setting = markdown ? \AppSettings.opensMarkdownLinksInSplit : \AppSettings.opensImageLinksInSplit
        let suite = "FileTabTests-\(UUID().uuidString)"
        let defaults = try #require(ScratchDefaults.make(suiteName: suite))
        let settings = AppSettings(defaults: defaults, domainName: suite)
        #expect(settings[keyPath: setting])
        settings[keyPath: setting] = false
        #expect(!AppSettings(defaults: defaults, domainName: suite)[keyPath: setting])
    }

    @Test func aChatImageFromALocalFileOpensATab() {
        func click(_ source: String, link: String? = nil, trust: MarkdownSourceTrust = .local, command: Bool = false) -> MarkdownImageClick {
            var media = MarkdownMedia(source: source, kind: .image)
            media.link = link
            return MarkdownImageClick(media, trust: trust, commandHeld: command)
        }
        #expect(click("/tmp/shot.png") == .openTab)
        #expect(click("file:///tmp/shot.png") == .openTab)
        #expect(click("/tmp/shot.png", command: true) == .openViewer)
        #expect(click("/tmp/shot.png", trust: .forge) == .openViewer)
        #expect(click("https://example.com/shot.png") == .openViewer)
        #expect(click("/tmp/shot.png", link: "https://example.com", command: true) == .followLink("https://example.com"))
    }

    @Test(arguments: ["png", "mp4"])
    func theCommandLineOpensMedia(fileExtension: String) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "FileTabTests-\(UUID().uuidString).\(fileExtension)")
        try Data("x".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let task = TaskStore.createTask(in: context, siblings: [])
        let handler = CLICommandHandler()
        let context = context
        handler.orderedWindows = { [] }
        handler.directories = TabDirectoryStore()
        handler.registerWindow(UUID(), .init(
            window: { nil },
            task: { id in task.id == id ? task : nil },
            taskIDForTab: { _ in task.id },
            context: context,
            reveal: { _ in }
        ))

        let response = await handler.handle(.openMarkdown(.init(path: url.path, taskID: task.id, select: false)))

        #expect(response.ok)
        #expect(task.tabs.first { $0.id == response.tabID }?.fileContent == FileTabContent(path: url.path))
    }

    @Test func aRefusalListsWhatOpens() {
        let refusal = FileTabContent.refusal(of: "/a/clip.webm")
        #expect(refusal.contains("/a/clip.webm"))
        for fileExtension in [".md", ".png", ".svg", ".mp4"] { #expect(refusal.contains(fileExtension)) }
    }
}
