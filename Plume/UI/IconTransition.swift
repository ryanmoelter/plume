import SwiftUI

/// An icon that changes in place with one short transition, the icon
/// counterpart of `FadeWipeText`. The first value shows without animation.
///
/// A change that keeps `slot` keeps the view, so an SF Symbol in it that
/// carries `.symbolReplaceTransition()` plays the replace effect. A change of
/// slot crossfades the old content out and the new in, overlapped rather than
/// side by side, so the line never holds both widths. With Reduce Motion on,
/// every change crossfades.
struct IconTransition<Value: Hashable, Content: View>: View {
    private let value: Value
    /// What the icon belongs to. A new key with the value means a different
    /// line took this one's place, so the icon changes without a transition.
    private let key: AnyHashable?
    private let slot: (Value) -> AnyHashable
    private let alignment: Alignment
    private let content: (Value) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Value

    static var change: Animation { .easeInOut(duration: 0.25) }
    static var reducedChange: Animation { .easeInOut(duration: 0.2) }

    /// Crossfades every change.
    init(_ value: Value, key: AnyHashable? = nil, alignment: Alignment = .center, @ViewBuilder content: @escaping (Value) -> Content) {
        self.init(value, key: key, alignment: alignment, slot: { AnyHashable($0) }, content: content)
    }

    init(
        _ value: Value,
        key: AnyHashable? = nil,
        alignment: Alignment = .center,
        slot: @escaping (Value) -> AnyHashable,
        @ViewBuilder content: @escaping (Value) -> Content
    ) {
        self.value = value
        self.key = key
        self.slot = slot
        self.alignment = alignment
        self.content = content
        _shown = State(initialValue: value)
    }

    var body: some View {
        ZStack(alignment: alignment) {
            ForEach([Shown(id: reduceMotion ? AnyHashable(shown) : slot(shown), value: shown)]) {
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

    private struct Shown: Identifiable {
        let id: AnyHashable
        let value: Value
    }

    private struct Keyed: Equatable {
        let key: AnyHashable?
        let value: Value
    }
}

extension View {
    /// The replace effect for a symbol whose name changes inside an
    /// `IconTransition` slot.
    func symbolReplaceTransition() -> some View {
        contentTransition(.symbolEffect(.replace))
    }
}
