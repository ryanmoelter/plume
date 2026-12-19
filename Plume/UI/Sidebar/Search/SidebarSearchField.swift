import AppKit
import SwiftUI

/// The sidebar's search across conversations. ↑ and ↓ move through the
/// results and preview each, Return opens one and Esc clears the query.
struct SidebarSearchField: View {
    let model: ConversationSearchModel

    var body: some View {
        SearchField(model: model, query: model.query, focusRequest: model.focusRequest)
            .frame(height: 28)
            .plumeID(
                AccessibilityID.sidebarSearchField,
                label: model.returnTabID == nil ? nil : "returns on escape",
                value: model.query,
                setValue: { model.setQuery($0) }
            )
    }
}

/// An AppKit field, so the arrows, Return and Esc arrive as commands rather
/// than as text, and focus is set without `FocusState`.
private struct SearchField: NSViewRepresentable {
    let model: ConversationSearchModel
    let query: String
    /// Read only so that a new request updates the field.
    let focusRequest: Int

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = FocusReportingSearchField(string: query)
        field.holdsFocus = { [weak coordinator = context.coordinator] in coordinator?.model.holdsFieldFocus ?? false }
        field.onFocus = { [weak coordinator = context.coordinator] in coordinator?.model.fieldDidTakeFocus() }
        field.onMoveToWindow = { [weak coordinator = context.coordinator, weak field] in
            guard let coordinator, let field else { return }
            coordinator.focusIfRequested(field)
        }
        field.placeholderString = "Search conversations"
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchChanged(_:))
        field.delegate = context.coordinator
        field.controlSize = .regular
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.model = model
        if field.stringValue != query { field.stringValue = query }
        context.coordinator.focusIfRequested(field)
    }

    final class FocusReportingSearchField: NSSearchField, PaneFocusHolding {
        var onFocus: (() -> Void)?
        var onMoveToWindow: (() -> Void)?
        var holdsFocus: () -> Bool = { false }

        var holdsFocusAgainstPaneClaims: Bool { holdsFocus() }

        override func becomeFirstResponder() -> Bool {
            let became = super.becomeFirstResponder()
            if became { onFocus?() }
            return became
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { onMoveToWindow?() }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var model: ConversationSearchModel
        private var isFocusScheduled = false

        init(model: ConversationSearchModel) {
            self.model = model
        }

        func focusIfRequested(_ field: NSSearchField) {
            guard model.wantsFieldFocus, !isFocusScheduled else { return }
            isFocusScheduled = true
            // Out of SwiftUI's update pass before moving first responder.
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self else { return }
                isFocusScheduled = false
                guard model.wantsFieldFocus, let field, let window = field.window else { return }
                if window.makeFirstResponder(field) {
                    field.currentEditor()?.selectAll(nil)
                }
                model.fieldDidTakeFocus()
            }
        }

        @objc func searchChanged(_ field: NSSearchField) {
            model.setQuery(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                model.moveSelection(by: -1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                model.moveSelection(by: 1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                model.openSelected()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                model.clear()
                return true
            default:
                return false
            }
        }
    }
}
