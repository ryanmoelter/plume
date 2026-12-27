import CoreGraphics
import Foundation

nonisolated enum SidebarRowID: Hashable {
    case group(UUID)
    /// The "Ungrouped" label.
    case ungrouped
    case task(UUID)
}

/// Where a dragged task or group would land, counted with it taken out.
nonisolated enum SidebarSlot: Equatable {
    /// In a group's tasks, or among the ungrouped ones when `group` is nil.
    case task(group: UUID?, index: Int)
    case group(index: Int)
}

/// The sidebar's groups and tasks, top to bottom.
nonisolated struct SidebarOrder: Equatable {
    struct Section: Equatable {
        /// Nil for the ungrouped tasks, which are always the last section.
        let group: UUID?
        var tasks: [UUID]
        var isOpen = true

        var header: SidebarRowID { group.map(SidebarRowID.group) ?? .ungrouped }
    }

    var sections: [Section]

    /// The rows on show, so none for a closed group's tasks.
    var rows: [SidebarRowID] {
        sections.flatMap { [$0.header] + ($0.isOpen ? $0.tasks.map(SidebarRowID.task) : []) }
    }

    /// The rows that move with `item`: a group takes its tasks along.
    func rows(movingWith item: SidebarDragItem) -> Set<SidebarRowID> {
        switch item {
        case .tab: []
        case .task(let id): [.task(id)]
        case .group(let id):
            Set(sections.filter { $0.group == id }.flatMap { [$0.header] + $0.tasks.map(SidebarRowID.task) })
        }
    }

    func moving(_ item: SidebarDragItem, to slot: SidebarSlot) -> SidebarOrder {
        var moved = removing(item)
        switch (item, slot) {
        case (.task(let id), .task(let group, let index)):
            guard moved != self, let section = moved.sections.firstIndex(where: { $0.group == group }) else { return self }
            moved.sections[section].tasks.insert(id, at: min(index, moved.sections[section].tasks.count))
        case (.group(let id), .group(let index)):
            guard let section = sections.first(where: { $0.group == id }) else { return self }
            moved.sections.insert(section, at: min(index, moved.sections.count - 1))
        default:
            return self
        }
        return moved
    }

    func removing(_ item: SidebarDragItem) -> SidebarOrder {
        var rest = self
        switch item {
        case .tab: break
        case .task(let id):
            for index in rest.sections.indices { rest.sections[index].tasks.removeAll { $0 == id } }
        case .group(let id): rest.sections.removeAll { $0.group == id }
        }
        return rest
    }
}

/// Finds where a held task or group would land from where the rows are.
///
/// `spans` are the rows as drawn, with the held item's blank space among
/// them. Slots are judged with that blank taken back out, so the answer
/// depends on the pointer and never on the last answer.
nonisolated struct SidebarSlotFinder {
    private struct Blank {
        let slot: SidebarSlot
        /// Where the held image sits when it fits this slot exactly.
        let center: CGFloat
    }

    private let blanks: [Blank]
    private let closedGroups: [(id: UUID, span: ClosedRange<CGFloat>)]
    private let headers: [UUID: ClosedRange<CGFloat>]

    /// `order` is the one on show. A row the lazy list has not loaded has no
    /// span, and offers no slot. `headerInset` is the space above a header
    /// within its row, and `headerHeight` the height of the header itself.
    init(
        holding item: SidebarDragItem,
        in order: SidebarOrder,
        spans: [SidebarRowID: ClosedRange<CGFloat>],
        headerHeight: CGFloat,
        headerInset: CGFloat
    ) {
        let drawn = order.rows.compactMap { row in spans[row].map { DragReorder.Item(id: row, span: $0) } }
        let closedUp = DragReorder.closedUp(DragReorder.inLayoutOrder(drawn), without: order.rows(movingWith: item), spacing: 0)
        let closed = Dictionary(uniqueKeysWithValues: closedUp.map { ($0.id, $0.span) })
        let rest = order.removing(item).sections

        switch item {
        case .tab:
            blanks = []
            closedGroups = []
        case .task(let id):
            let height = spans[.task(id)].map { $0.upperBound - $0.lowerBound } ?? 0
            blanks = rest.filter(\.isOpen).flatMap { section in
                ([section.header] + section.tasks.map(SidebarRowID.task)).enumerated().compactMap { index, row in
                    closed[row].map {
                        Blank(slot: .task(group: section.group, index: index), center: $0.upperBound + height / 2)
                    }
                }
            }
            closedGroups = rest.compactMap { section in
                guard !section.isOpen, let id = section.group, let span = spans[section.header] else { return nil }
                return (id, span)
            }
        case .group:
            blanks = rest.enumerated().compactMap { index, section in
                closed[section.header].map {
                    Blank(slot: .group(index: index), center: $0.lowerBound + headerInset + headerHeight / 2)
                }
            }
            closedGroups = []
        }
        headers = Dictionary(uniqueKeysWithValues: rest.compactMap { section in
            guard let id = section.group, let span = closed[section.header] else { return nil }
            return (id, span)
        })
    }

    /// The closed group whose header the held image is over.
    func closedGroup(at center: CGFloat) -> UUID? {
        closedGroups.first { $0.span.contains(center) }?.id
    }

    /// `current` is the slot already on show, and stays the answer while no
    /// row that could offer another is loaded. A group in `sprung` opened
    /// under the held item, so until the item leaves the group, its header
    /// counts as its first slot.
    func slot(at center: CGFloat, keeping current: SidebarSlot?, sprung: Set<UUID>) -> SidebarSlot? {
        DragReorder.steady(center, keeping: current) { center in
            if case .task(let group?, _) = current, sprung.contains(group), let header = headers[group] {
                let first = SidebarSlot.task(group: group, index: 0)
                if let end = self.center(of: first), center >= header.lowerBound, center <= end { return first }
            }
            return blanks.min { abs($0.center - center) < abs($1.center - center) }?.slot ?? current
        }
    }

    /// Where the held image's center ends up once it lands in `slot`.
    func center(of slot: SidebarSlot) -> CGFloat? {
        blanks.first { $0.slot == slot }?.center
    }
}
