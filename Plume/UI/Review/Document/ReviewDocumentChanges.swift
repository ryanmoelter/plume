import Foundation

/// The table edits that turn one document into the next. `removed` indexes
/// the old rows; `inserted` and `reloaded` index the new ones.
nonisolated struct ReviewDocumentChanges: Equatable, Sendable {
    var removed = IndexSet()
    var inserted = IndexSet()
    var reloaded = IndexSet()

    var isEmpty: Bool { removed.isEmpty && inserted.isEmpty && reloaded.isEmpty }

    /// Files pair up by path. Within a pair, the rows both ends share by
    /// identity stay, and the run between them is reloaded when it keeps
    /// its length or replaced when it doesn't. That is linear in the rows,
    /// which a general diff of a 10,000-line file is not, and a save
    /// changes one run.
    static func between(_ old: [ReviewDocumentSegment], _ new: [ReviewDocumentSegment]) -> ReviewDocumentChanges {
        var changes = ReviewDocumentChanges()
        let difference = new.map(\.path).difference(from: old.map(\.path))
        var removedSegments = Set<Int>()
        var insertedSegments = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removedSegments.insert(offset)
            case .insert(let offset, _, _): insertedSegments.insert(offset)
            }
        }
        var oldStarts: [Int] = []
        var start = 0
        for segment in old {
            oldStarts.append(start)
            start += segment.rows.count
        }
        var newStarts: [Int] = []
        start = 0
        for segment in new {
            newStarts.append(start)
            start += segment.rows.count
        }
        for index in removedSegments {
            changes.removed.insert(integersIn: oldStarts[index] ..< oldStarts[index] + old[index].rows.count)
        }
        for index in insertedSegments {
            changes.inserted.insert(integersIn: newStarts[index] ..< newStarts[index] + new[index].rows.count)
        }
        let keptOld = old.indices.filter { !removedSegments.contains($0) }
        let keptNew = new.indices.filter { !insertedSegments.contains($0) }
        for (oldIndex, newIndex) in zip(keptOld, keptNew) {
            changes.compare(old[oldIndex].rows, at: oldStarts[oldIndex], with: new[newIndex].rows, at: newStarts[newIndex])
        }
        return changes
    }

    private mutating func compare(_ old: [ReviewDocumentRow], at oldStart: Int, with new: [ReviewDocumentRow], at newStart: Int) {
        guard old != new else { return }
        let shorter = min(old.count, new.count)
        var prefix = 0
        while prefix < shorter, old[prefix].identity == new[prefix].identity {
            if old[prefix] != new[prefix] { reloaded.insert(newStart + prefix) }
            prefix += 1
        }
        var suffix = 0
        while suffix < shorter - prefix,
              old[old.count - 1 - suffix].identity == new[new.count - 1 - suffix].identity {
            if old[old.count - 1 - suffix] != new[new.count - 1 - suffix] {
                reloaded.insert(newStart + new.count - 1 - suffix)
            }
            suffix += 1
        }
        let oldMiddle = prefix ..< old.count - suffix
        let newMiddle = prefix ..< new.count - suffix
        if oldMiddle.count == newMiddle.count {
            for offset in 0 ..< newMiddle.count where old[oldMiddle.lowerBound + offset] != new[newMiddle.lowerBound + offset] {
                reloaded.insert(newStart + newMiddle.lowerBound + offset)
            }
        } else {
            removed.insert(integersIn: oldStart + oldMiddle.lowerBound ..< oldStart + oldMiddle.upperBound)
            inserted.insert(integersIn: newStart + newMiddle.lowerBound ..< newStart + newMiddle.upperBound)
        }
    }
}
