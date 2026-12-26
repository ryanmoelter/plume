import SwiftUI

extension FileTabContent {
    var symbol: String {
        switch self {
        case .markdown: "doc.text"
        case .image: "photo"
        case .video: "video"
        }
    }
}

/// A file tab on an image or a video. Unmounted while hidden; the document in
/// `FileMediaStore` keeps the media across mounts.
struct FileMediaTabView: View {
    let tab: TaskTab
    let isVisible: Bool
    let isFocused: Bool

    @Environment(\.paneAnchor) private var paneAnchor
    @State private var document: FileMediaDocument?
    @State private var zoom: FileImageZoom?

    var body: some View {
        ZStack {
            if let document, let zoom {
                FileMediaView(document: document, zoom: zoom, isFocused: isVisible && isFocused)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // An image takes the zoom keys. Otherwise nothing here takes typing,
        // so it only has to leave the tab before it.
        .claimsPaneFocus(isVisible: isVisible, isFocused: isFocused) {
            guard let window = paneAnchor?.window else { return }
            if let image = zoom?.scrollView, image.window === window {
                image.takeKeyboard()
            } else {
                window.makeFirstResponder(nil)
            }
        }
        .onAppear {
            guard document == nil, let path = tab.markdownPath else { return }
            let document = FileMediaStore.shared.show(tabID: tab.id, path: path)
            zoom = FileImageZoom(saved: document.savedZoom)
            self.document = document
        }
        .onDisappear {
            guard let document else { return }
            FileMediaStore.shared.hide(tabID: tab.id, document)
            self.document = nil
            zoom = nil
        }
    }
}

private struct FileMediaView: View {
    let document: FileMediaDocument
    let zoom: FileImageZoom
    let isFocused: Bool

    var body: some View {
        ZStack {
            switch document.phase {
            case .loading:
                ProgressView()
                    .controlSize(.small)
                    .transition(.opacity)
            case .image(let image, let isAnimated):
                FileImageCanvas(
                    image: image, isAnimated: isAnimated, zoom: zoom, fileName: document.fileName, isFocused: isFocused
                )
                    .transition(.opacity)
            case .video(let player, let naturalSize):
                InlineVideoPlayer(file: document.url, player: player)
                    .fittedInTab(naturalSize)
                    .transition(.opacity)
            case .failed(.tooLarge):
                failed("\(document.fileName) Is Too Large to Show", message: "Another app may be able to open it.")
            case .failed(.unreadable):
                failed(
                    "Can't Show \(document.fileName)",
                    message: document.content == .video
                        ? "The video may be damaged or incomplete, or in a format Plume can't play."
                        : "The image may be damaged or incomplete."
                )
            case .missing:
                ContentUnavailableView(
                    "\(document.fileName) Is Missing",
                    systemImage: "trash",
                    description: Text("The file was deleted or moved. If it comes back, it shows here again.")
                )
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .plumeID(AccessibilityID.fileMedia, label: document.fileName, value: document.phase.word)
        .animation(.easeOut(duration: 0.2), value: document.phase.word)
    }

    private func failed(_ title: String, message: String) -> some View {
        let open = { FileTabActions.openInDefaultApp(path: document.path) }
        let reveal = { FileTabActions.revealInFinder(path: document.path) }
        return ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Open in Default App", action: open)
                .plumeID(AccessibilityID.fileMediaOpenButton, label: document.fileName, invoke: open)
            Button("Reveal in Finder", action: reveal)
                .plumeID(AccessibilityID.fileMediaRevealButton, label: document.fileName, invoke: reveal)
        }
        .transition(.opacity)
    }
}
