import Foundation

/// A budget line or goal that was renamed or deleted. Kept so entries made under the old name on another device still find
/// their line, and so a starter line that was renamed or deleted doesn't come back from a second device.
struct LineChangeInfo: Equatable {
    enum Kind: String { case line, goal, month, entries }
    var kind: Kind = .line
    var from: String
    /// The new name, or where a deleted line's entries went (nil: they kept its name).
    var to: String?
    var removed = false
    var at: Date
}

struct LineHistory: Equatable {
    private var byName: [String: LineChangeInfo] = [:]
    /// Every change, including the ones another device's newer change to the same name set aside.
    private var all: [LineChangeInfo] = []

    /// The newest change to a name wins if two devices each recorded one.
    init(_ changes: [LineChangeInfo], kind: LineChangeInfo.Kind = .line) {
        for change in changes where change.kind == kind {
            all.append(change)
            let key = change.from.lowercased()
            if let known = byName[key], (known.at, known.to ?? "") >= (change.at, change.to ?? "") { continue }
            byName[key] = change
        }
    }
    var isEmpty: Bool { byName.isEmpty }
    func change(of name: String) -> LineChangeInfo? { byName[name.lowercased()] }

    /// Where a name leads now, through every later rename and, unless `renamesOnly`, deletion that moved its entries.
    /// The name itself if it never changed; nil if the line was deleted (and its entries kept their name).
    func current(_ name: String, renamesOnly: Bool = false) -> String? {
        var name = name, visited = Set<String>()
        var since = Date.distantPast
        while let change = byName[name.lowercased()], change.at >= since, visited.insert(name.lowercased()).inserted {
            if change.removed, renamesOnly { return nil }
            guard let next = change.to else { return nil }
            name = next; since = change.at     // a name freed by an older rename is another line's now
        }
        return name
    }

    /// The name entries are under now that a change took to another line: followed from there, whether or not that line is still one.
    func entriesNow(after change: LineChangeInfo) -> String? {
        guard var name = change.to else { return nil }
        var since = change.at, visited: Set<String> = [change.from.lowercased()]
        while let next = byName[name.lowercased()], next.at >= since, visited.insert(name.lowercased()).inserted, let to = next.to { name = to; since = next.at }
        return name
    }

    /// Whether a name's changes end in a deletion, whatever it was renamed to first.
    func endsDeleted(_ name: String) -> Bool {
        var name = name, visited = Set<String>()
        var since = Date.distantPast
        while let change = byName[name.lowercased()], change.at >= since, visited.insert(name.lowercased()).inserted {
            guard !change.removed, let next = change.to else { return true }
            name = next; since = change.at
        }
        return false
    }

    /// The live line an entry with this category belongs to, when its own name is no longer a line. Nil when there's
    /// nothing to correct.
    func correction(for category: String, live: Set<String>, renamesOnly: Bool = false) -> String? {
        guard !live.contains(category), let now = lineNow(for: category, live: live, renamesOnly: renamesOnly), now != category else { return nil }
        return now
    }

    /// Where a fund's money went that was last known by this name. The other device may have renamed it differently, or put it in another
    /// one, under the name it had before: then nothing leads on from this one.
    func potNow(for name: String, live: Set<String>) -> String? {
        if let now = lineNow(for: name, live: live) { return now }
        guard change(of: name) == nil else { return current(name) }
        // Back through every name it had before.
        var known: Set<String> = [name.lowercased()], names = [name], ends: String?
        while !names.isEmpty {
            let before = all.filter { change in !change.removed && !known.contains(change.from.lowercased()) && names.contains { change.to?.caseInsensitiveCompare($0) == .orderedSame } }
                .sorted { ($0.at, $0.from) > ($1.at, $1.from) }.map(\.from)
            for name in before { if let now = lineNow(for: name, live: live) { return now }; ends = ends ?? current(name) }
            known.formUnion(before.map { $0.lowercased() }); names = before
        }
        return ends
    }

    /// The live line a name leads to. Two devices can rename one line differently before they sync: iCloud keeps one of the
    /// names, not always the newer one, so when the newest change leads to no line, the other device's name is tried.
    func lineNow(for name: String, live: Set<String>, renamesOnly: Bool = false) -> String? {
        func find(_ name: String) -> String? { live.contains(name) ? name : live.first { $0.caseInsensitiveCompare(name) == .orderedSame } }
        func same(_ a: String?, _ b: String) -> Bool { a?.caseInsensitiveCompare(b) == .orderedSame }
        if let change = change(of: name) {
            guard let now = current(name, renamesOnly: renamesOnly) else { return nil }     // deleted: entries keep its name
            if let line = find(now) { return line }
            if change.removed { return nil }
        } else if let line = find(name) { return line }
        // The names this one was changed from, and what else each of those was changed to.
        let origins = [name] + all.filter { !$0.removed && same($0.to, name) }.map(\.from)
        let others = all.filter { change in !change.removed && origins.contains { same(change.from, $0) } && !same(change.to, name) }
        return others.sorted { ($0.at, $0.to ?? "") > ($1.at, $1.to ?? "") }.lazy.compactMap { $0.to.flatMap { self.current($0, renamesOnly: renamesOnly) }.flatMap(find) }.first
    }
}

enum BudgetNames {
    static let maxLength = 40

    enum Problem: Equatable {
        case empty, tooLong, reserved, duplicate(String)
        var message: String {
            switch self {
            case .empty: "Give it a name."
            case .tooLong: "Keep the name to \(BudgetNames.maxLength) characters or fewer."
            case .reserved: "Stabilis uses that name for all everyday lines together. Choose another."
            case .duplicate(let name): "You already have “\(name)”. Each needs its own name."
            }
        }
    }

    static func clean(_ name: String) -> String {
        name.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// - Parameter others: every other line's (or goal's) name, not the one being edited.
    static func problem(_ name: String, others: [String]) -> Problem? {
        let name = clean(name)
        if name.isEmpty { return .empty }
        if name.count > maxLength { return .tooLong }
        if name.caseInsensitiveCompare(NetAllocator.flexibleName) == .orderedSame { return .reserved }
        return others.first { $0.caseInsensitiveCompare(name) == .orderedSame }.map(Problem.duplicate)
    }
}

/// One line as far as its place in the plan is concerned.
struct LinePlace: Equatable {
    var id: UUID
    var name: String
    var group: String
    /// 0 until the person first changes the order; until then everything is alphabetical.
    var order: Int = 0
}

enum PlanOrder {
    /// Groups in the order of their first line, each with its lines in order. Ties are alphabetical.
    static func groups(_ lines: [LinePlace]) -> [(name: String, lines: [LinePlace])] {
        Dictionary(grouping: lines, by: \.group).map { name, lines in
            (name: name, lines: lines.sorted { ($0.order, $0.name, $0.id.uuidString) < ($1.order, $1.name, $1.id.uuidString) })
        }.sorted { ($0.lines.first?.order ?? 0, $0.name) < ($1.lines.first?.order ?? 0, $1.name) }
    }
    static func sorted(_ lines: [LinePlace]) -> [LinePlace] { groups(lines).flatMap(\.lines) }

    /// The order numbers (from 1) that keep these groups and lines exactly as listed.
    static func numbers(_ groups: [(name: String, lines: [LinePlace])]) -> [UUID: Int] {
        Dictionary(groups.flatMap(\.lines).enumerated().map { ($0.element.id, $0.offset + 1) }, uniquingKeysWith: { a, _ in a })
    }
    /// After a line was added or given another group: it goes last in its group (a new group goes last). Empty while the
    /// plan is still alphabetical, which already puts it in its place.
    static func placingLast(_ id: UUID, in lines: [LinePlace]) -> [UUID: Int] {
        guard let line = lines.first(where: { $0.id == id }), lines.contains(where: { $0.order != 0 }) else { return [:] }
        var all = groups(lines.filter { $0.id != id })
        if let index = all.firstIndex(where: { $0.name == line.group }) { all[index].lines.append(line) } else { all.append((line.group, [line])) }
        return numbers(all)
    }
    /// After moving a group up (-1) or down (1).
    static func moving(group: String, by step: Int, in lines: [LinePlace]) -> [UUID: Int] {
        var all = groups(lines)
        guard let index = all.firstIndex(where: { $0.name == group }), all.indices.contains(index + step) else { return numbers(all) }
        all.swapAt(index, index + step)
        return numbers(all)
    }
    /// After dragging lines within their group.
    static func moving(in group: String, from source: IndexSet, to destination: Int, lines: [LinePlace]) -> [UUID: Int] {
        var all = groups(lines)
        guard let index = all.firstIndex(where: { $0.name == group }) else { return numbers(all) }
        let moved = source.map { all[index].lines[$0] }, before = source.filter { $0 < destination }.count
        for offset in source.sorted(by: >) { all[index].lines.remove(at: offset) }
        all[index].lines.insert(contentsOf: moved, at: destination - before)
        return numbers(all)
    }
}

/// Which copies of a line (or goal) to drop when iCloud brings another device's.
enum BudgetDuplicates {
    struct Copy: Equatable {
        var id: UUID
        var name: String
        var createdAt: Date
        /// Added by the person rather than by the starter budget.
        var addedByHand = false
    }

    /// Copies to delete. One line is kept per name: the person's own over an untouched starter one, then the oldest, ties by
    /// id, so every device keeps the same one. A starter
    /// line under a name since renamed is a copy of the renamed line; under a name since deleted, it's gone.
    static func toDelete(_ copies: [Copy], history: LineHistory, starterNames: Set<String>) -> Set<UUID> {
        let live = Set(copies.map { $0.name.lowercased() }), starters = Set(starterNames.map { $0.lowercased() })
        var gone = Set<UUID>(), groups: [String: [Copy]] = [:]
        for copy in copies {
            let own = copy.name.lowercased()
            guard !copy.addedByHand, starters.contains(own), history.change(of: own) != nil else { groups[own, default: []].append(copy); continue }
            if history.endsDeleted(own) { gone.insert(copy.id); continue }
            // Only when the renamed line is really here: until then this may be that very line, its new name still on the way.
            guard let now = history.lineNow(for: own, live: live.subtracting([own])), now != own else { groups[own, default: []].append(copy); continue }
            groups[now, default: []].append(copy)
        }
        for (name, group) in groups where group.count > 1 {
            let sorted = group.sorted { a, b in
                (a.name.lowercased() == name ? 0 : 1, a.addedByHand ? 0 : 1, a.createdAt, a.id.uuidString) < (b.name.lowercased() == name ? 0 : 1, b.addedByHand ? 0 : 1, b.createdAt, b.id.uuidString)
            }
            gone.formUnion(sorted.dropFirst().map(\.id))
        }
        return gone
    }
}
