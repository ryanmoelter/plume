import AppKit
import SwiftUI

struct IssuePropertyMenu: View {
    struct Choice: Hashable {
        let id: String
        let title: String
        let icon: Icon
    }

    enum Icon: Hashable {
        case workflow(StatusGlyph, Color)
        case symbol(String, Color = .secondary)
        case priority(Int)
        case person(String?)

        var glyph: (StatusGlyph, Color)? {
            switch self {
            case let .workflow(glyph, color): (glyph, color)
            case let .symbol(symbol, color): (.symbol(symbol), color)
            case .priority(1): (.symbol("exclamationmark.square.fill"), .orange)
            default: nil
            }
        }

        @ViewBuilder var label: some View {
            if let (glyph, color) = glyph {
                StatusGlyphView(glyph).symbolRenderingMode(.monochrome).foregroundStyle(color)
            } else if let image {
                Image(nsImage: image).resizable().scaledToFit().foregroundStyle(.secondary)
            }
        }

        var image: NSImage? {
            if let (glyph, color) = glyph {
                return glyph.menuImage(side: 16, color: NSColor(color))
            }
            switch self {
            case .workflow, .symbol: return nil
            case .priority(let priority) where (2...4).contains(priority):
                return Self.bars(count: 5 - priority)
            case .priority:
                return NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)
            case .person(nil):
                return NSImage(systemSymbolName: "person.crop.circle.dashed", accessibilityDescription: nil)
                    ?? NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: nil)
            case .person(let name?):
                return Self.avatar(name)
            }
        }

        private static func bars(count: Int) -> NSImage {
            let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
                for index in 0..<3 {
                    NSColor.black.withAlphaComponent(index < count ? 1 : 0.24).setFill()
                    let rect = NSRect(x: CGFloat(1 + 5 * index), y: 2, width: 3, height: CGFloat(5 + 4 * index))
                    NSBezierPath(roundedRect: rect, xRadius: 0.8, yRadius: 0.8).fill()
                }
                return true
            }
            image.isTemplate = true
            return image
        }

        static func avatar(_ name: String) -> NSImage {
            let initials = String(name.split(whereSeparator: \.isWhitespace).prefix(2).compactMap(\.first)).uppercased()
            let hue = CGFloat(name.utf8.reduce(0) { ($0 * 31 + Int($1)) % 360 }) / 360
            return NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
                NSColor(hue: hue, saturation: 0.7, brightness: 0.73, alpha: 1).setFill()
                NSBezierPath(ovalIn: rect).fill()
                let label = NSAttributedString(string: initials, attributes: [
                    .font: NSFont.systemFont(ofSize: 8, weight: .medium), .foregroundColor: NSColor.white
                ])
                let size = label.size()
                label.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
                return true
            }
        }
    }

    let id: String
    let title: String
    let current: Choice
    let choices: [Choice]
    let select: (String) -> Void
    var checked: Set<String>?

    @State private var hovering = false

    var body: some View {
        IssuePropertyLabel(value: current.title, hovering: hovering) {
            current.icon.label
        }
        .overlay { Popup(title: title, value: current.title, makeMenu: makeMenu) }
        .plumeHover { hovering = $0 }
        .help("\(title) · \(current.title)")
        .plumeID(id, label: title, value: current.title)
        .plumeMenuItems(id + "-item", choices, label: { $0.title }, invoke: { select($0.id) })
        .disabled(choices.isEmpty)
        .padding(.horizontal, -Spacing.xxs)
    }

    func makeMenu() -> NSMenu {
        let menu = RowMenu.make(choices.map { choice in
            .action(choice.title, id + "-item", isEnabled: true) { select(choice.id) }
        })
        for (item, choice) in zip(menu.items, choices) {
            item.image = choice.icon.image
            if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
            item.state = (checked?.contains(choice.id) ?? (choice.id == current.id)) ? .on : .off
        }
        return menu
    }

    private struct Popup: NSViewRepresentable {
        let title: String
        let value: String
        let makeMenu: () -> NSMenu

        func makeNSView(context: Context) -> SymbolMenuPopupButton {
            let button = SymbolMenuPopupButton()
            button.isBordered = false
            button.title = ""
            button.target = button
            button.action = #selector(SymbolMenuPopupButton.showMenu)
            return button
        }

        func updateNSView(_ button: SymbolMenuPopupButton, context: Context) {
            button.setAccessibilityLabel(title)
            button.setAccessibilityValue(value)
            button.isEnabled = context.environment.isEnabled
            button.makeMenu = makeMenu
        }
    }
}

struct IssuePropertyLabel<Icon: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    let value: String
    let hovering: Bool
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(spacing: Spacing.xs) {
            icon.frame(width: 16, height: 16)
            Text(value).lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 24)
        .padding(.horizontal, Spacing.xxs)
        .background(.primary.opacity(hovering && isEnabled ? 0.07 : 0), in: RoundedRectangle(cornerRadius: CornerRadius.medium))
        .contentShape(Rectangle())
    }
}
