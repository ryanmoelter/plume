import AppKit
import SwiftUI

/// Takes drags of Plume's own items over the area it fills.
///
/// An AppKit view rather than `onDrop`, so the dropped item can appear under
/// the drag image and move only once that image is gone.
struct InAppDropArea: NSViewRepresentable {
    /// The item moved to a point, measured from the area's top left. Returns
    /// whether it would drop there.
    let update: (SidebarDragItem, CGPoint) -> Bool
    let exit: () -> Void
    /// Drops the item with its drag image centered at the second point, and
    /// returns whether it landed.
    let drop: (SidebarDragItem, CGPoint, CGPoint?) -> Bool

    func makeNSView(context: Context) -> AreaView {
        let view = AreaView()
        view.registerForDraggedTypes([.string])
        view.area = self
        return view
    }

    func updateNSView(_ view: AreaView, context: Context) {
        view.area = self
    }

    final class AreaView: NSView {
        var area: InAppDropArea?
        /// Long enough for the window server to take the drag image down.
        private static let imageRemoval: Duration = .milliseconds(35)

        override var isFlipped: Bool { true }

        /// AppKit finds a drag's destination by registration, so clicks can
        /// pass through.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            draggingUpdated(sender)
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            guard let item = Self.item(of: sender) else { return [] }
            guard isUncovered(at: sender) else {
                area?.exit()
                return []
            }
            return area?.update(item, location(of: sender)) == true ? .move : []
        }

        override func draggingExited(_ sender: (any NSDraggingInfo)?) {
            area?.exit()
        }

        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            sender.animatesToDestination = false
            return true
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let item = Self.item(of: sender), isUncovered(at: sender),
                  area?.drop(item, location(of: sender), imageCenter(of: sender)) == true
            else { return false }
            // The image goes as soon as this returns, so the item has to be
            // on screen beneath it by then.
            window?.layoutIfNeeded()
            window?.displayIfNeeded()
            CATransaction.flush()
            // Not from `concludeDragOperation`, which never comes to a view
            // the drop itself removed.
            Task {
                try? await Task.sleep(for: Self.imageRemoval)
                InAppDrag.shared.settle()
            }
            return true
        }

        /// The drag image's own center where it reports one, since the grab
        /// point is known only to within the distance that starts a drag.
        private func imageCenter(of sender: any NSDraggingInfo) -> CGPoint? {
            guard let expected = InAppDrag.shared.held?.center(pointer: location(of: sender)) else { return nil }
            var frame: CGRect?
            sender.enumerateDraggingItems(for: self, classes: [NSPasteboardItem.self]) { dragged, _, _ in
                frame = dragged.draggingFrame
            }
            guard let frame, abs(frame.midX - expected.x) < 12, abs(frame.midY - expected.y) < 12 else { return expected }
            return CGPoint(x: frame.midX, y: frame.midY)
        }

        /// Whether the pointer is clear of the bars this area scrolls under.
        private func isUncovered(at sender: any NSDraggingInfo) -> Bool {
            guard let scrollView = enclosingScrollView else { return true }
            let insets = scrollView.contentInsets
            let point = scrollView.convert(sender.draggingLocation, from: nil)
            let bounds = scrollView.bounds
            let fromTop = scrollView.isFlipped ? point.y - bounds.minY : bounds.maxY - point.y
            return fromTop >= insets.top && bounds.height - fromTop >= insets.bottom
        }

        private func location(of sender: any NSDraggingInfo) -> CGPoint {
            convert(sender.draggingLocation, from: nil)
        }

        /// `InAppDrag` keeps its item for a grace period after the button
        /// comes up, so a drag from elsewhere has to be told apart by its
        /// source.
        private static func item(of sender: any NSDraggingInfo) -> SidebarDragItem? {
            let drag = InAppDrag.shared
            if sender.draggingSource != nil || drag.isReplayed, let item = drag.item { return item }
            return sender.draggingPasteboard.string(forType: .string).flatMap(SidebarDragItem.init(payload:))
        }
    }
}
