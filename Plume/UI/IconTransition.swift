import SwiftUI

/// An icon that changes in place with one short transition, the icon
/// counterpart of `FadeWipeText`. The first value shows without animation.
///
/// A change between two values `isSymbol` accepts keeps the view, so an SF
/// Symbol in it that carries `.symbolReplaceTransition()` plays the replace
/// effect. Any other change crossfades the old content out and the new in,
/// overlapped rather than side by side, so the line never holds both widths.
/// With Reduce Motion on, every change crossfades.
struct IconTransition<Value: Hashable, Content: View>: View {
    private let value: Value
    /// What the icon belongs to. A new key with the value means a different
    /// line took this one's place, so the icon changes without a transition.
    private let key: AnyHashable?
    private let isSymbol: (Value) -> Bool
    private let alignment: Alignment
    private let content: (Value) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Value

    static var change: Animation { .easeInOut(duration: 0.25) }
    static var reducedChange: Animation { .easeInOut(duration: 0.2) }

    /// Crossfades every change.
    init(_ value: Value, key: AnyHashable? = nil, alignment: Alignment = .center, @ViewBuilder content: @escaping (Value) -> Content) {
        self.init(value, key: key, alignment: alignment, isSymbol: { _ in false }, content: content)
    }

    init(
        _ value: Value,
        key: AnyHashable? = nil,
        alignment: Alignment = .center,
        isSymbol: @escaping (Value) -> Bool,
        @ViewBuilder content: @escaping (Value) -> Content
    ) {
        self.value = value
        self.key = key
        self.isSymbol = isSymbol
        self.alignment = alignment
        self.content = content
        _shown = State(initialValue: value)
    }

    var body: some View {
        ZStack(alignment: alignment) {
            ForEach([Shown(id: reduceMotion || !isSymbol(shown) ? AnyHashable(shown) : Self.symbolSlot, value: shown)]) {
                content($0.value)
                    .transition(.opacity)
            }
        }
        .onChange(of: Keyed(key: key, value: value)) { old, new in
            if old.key != new.key {
                var unanimated = Transaction()
                unanimated.disablesAnimations = true
                withTransaction(unanimated) { shown = new.value }
            } else {
                withAnimation(reduceMotion ? Self.reducedChange : Self.change) { shown = new.value }
            }
        }
    }

    private static var symbolSlot: AnyHashable { "symbol" }

    private struct Shown: Identifiable {
        let id: AnyHashable
        let value: Value
    }

    private struct Keyed: Equatable {
        let key: AnyHashable?
        let value: Value
    }
}

extension IconTransition where Value == String {
    /// An SF Symbol by name, replaced in place on every change.
    init(symbol name: String, key: AnyHashable? = nil, alignment: Alignment = .center, @ViewBuilder content: @escaping (String) -> Content) {
        self.init(name, key: key, alignment: alignment, isSymbol: { _ in true }, content: content)
    }
}

extension View {
    /// The replace effect for a symbol whose name changes inside an
    /// `IconTransition` slot.
    func symbolReplaceTransition() -> some View {
        contentTransition(.symbolEffect(.replace))
    }
}
