import Foundation

/// What became of a fund that isn't one any more.
enum PotEnd: Equatable {
    /// Its money can be assigned again.
    case free
    /// Another fund has it now.
    case pot(String)
    /// A goal of the same name goes on holding what was moved there. What the plan put in it, that nobody is known to have moved, is free.
    case kept
}

extension NetCarry {
    /// Everything `carry` goes by.
    struct Records {
        var nets: [(date: Date, amount: Double)]
        var entries: [LedgerEntry]
        var lines: [PlanLine]
        var removed: [PlanLine] = []
        var assigned: [NetAssigned]
        var taxLineName: String
        var setAside: [String: Double] = [:]
        var balances: [String: Double] = [:]
        var balancesAt: [String: Date] = [:]
        var fundPaid: [String: [String: Double]] = [:]
        var moved: [NetAssigned] = []
        var taxPaid: [(date: Date, amount: Double, fromReserve: Double)] = []
        /// How many entries the person deleted later than in their own month, by that month and the line they were under.
        var deleted: [String: [String: Int]] = [:]
        /// What was there when tracking began. It's what every earlier month came to, so months are followed from `start`, the first of its
        /// month, and no Net from before it is among `nets`.
        var opening: (start: Date, amount: Double)?

        /// Those from before a month, by line.
        func deleted(before month: String) -> [String: Int] { deleted.filter { $0.key < month }.values.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: +) } }
        func isTax(_ name: String) -> Bool { name.caseInsensitiveCompare(taxLineName) == .orderedSame }
        /// What was recorded as put in a pot.
        func recorded(_ name: String) -> Double {
            let toTax = AllocationTarget.Kind.tax.rawValue, toFund = AllocationTarget.Kind.fund.rawValue, extra = AllocationTarget.Kind.extra.rawValue
            return assigned.filter { isTax(name) ? $0.kind == toTax || ($0.kind == extra && $0.target == name) : [toFund, extra].contains($0.kind) && $0.target == name }.reduce(0) { $0 + $1.amount }
                + moved.filter { $0.target == name }.reduce(0) { $0 + $1.amount } + (isTax(name) ? setAside.values.reduce(0, +) : 0)
        }
        /// Each pot's balance, but for what was recorded as put in it, and with what the balance came down for in purchases since a month began:
        /// neither that, nor taking back Net it was given and had paid out, is money put in or taken out by hand.
        func own(since month: String) -> [String: Double] {
            Dictionary(lines.filter { $0.isFund || isTax($0.name) }.map { line in
                (line.name, (balances[line.name] ?? 0) - recorded(line.name) + (fundPaid[line.name] ?? [:]).filter { $0.key >= month }.values.reduce(0, +))
            }, uniquingKeysWith: { a, _ in a })
        }
        /// The plan of the months before one, by the lines there are now, and what became of the ones that are gone.
        func plan(before month: String, ended: (String) -> PotEnd) -> [String] {
            let parts = month.split(separator: "-").compactMap { Int($0) }, year = parts.first ?? 0, number = parts.last ?? 1
            let previous = number > 1 ? String(format: "%04d-%02d", year, number - 1) : String(format: "%04d-12", year - 1)
            // (The month before isn't named: whether or not a line has been edited since, that's the plan it had.)
            func text(_ line: PlanLine, _ kind: String) -> String {
                let past = line.past.filter { $0.through < month }.map { "\($0.through == previous ? "" : $0.through + " ")\($0.limit) \($0.isFlexible) \($0.isFund) \($0.dueDay ?? 0)" }, last = line.planned(in: previous)
                // The rest of those months go by whatever came next.
                let rest = line.past.contains { $0.through == previous } ? [] : ["\(last.monthlyLimit) \(last.isFlexible) \(last.isFund) \(last.dueDay ?? 0)"]
                return ([line.name, kind] + past + rest).joined(separator: "|")
            }
            return (lines.map { text($0, isTax($0.name) ? "tax" : $0.isFund ? "fund" : "") } + removed.map { text($0, "gone \(ended($0.name))") }).sorted()
        }
        /// What came in and went out before a month, whatever line it's under.
        func totals(before month: String, calendar: Calendar) -> Totals {
            guard let start = calendar.startOfMonth(key: month) else { return Totals() }
            let past = entries.filter { $0.date < start && $0.date >= opening?.start ?? .distantPast }
            // (Every entry counts toward whether the rest is still arriving: a checkpoint from before the starting money did count them.)
            let opened = opening.flatMap { $0.start <= start ? $0.amount : nil } ?? 0
            return Totals(net: opened + nets.filter { $0.date < start }.reduce(0) { $0 + $1.amount }, spent: past.filter(\.isPersonalExpense).total, count: entries.filter { $0.date < start }.count)
        }
        /// How many purchases and refunds each line had before a month.
        func counts(before month: String, calendar: Calendar) -> [String: Int] {
            guard let start = calendar.startOfMonth(key: month) else { return [:] }
            return Dictionary(entries.filter { $0.date < start && $0.isPersonalExpense }.map { ($0.category, 1) }, uniquingKeysWith: +)
        }
        /// Only what's from before a month. The entries, only as far back as months followed from `since` look.
        func before(_ month: String, since: String? = nil, calendar: Calendar) -> Records {
            guard let start = calendar.startOfMonth(key: month) else { return self }
            var past = self
            let from = since.flatMap { calendar.startOfMonth(key: $0) }?.addingTimeInterval(-62 * 86_400) ?? .distantPast
            past.nets = nets.filter { $0.date < start }; past.entries = entries.filter { $0.date < start && $0.date >= from }; past.assigned = assigned.filter { $0.month < month }
            past.setAside = setAside.filter { $0.key < month }; past.moved = moved.filter { $0.month < month }; past.taxPaid = taxPaid.filter { $0.date < start }
            if let opening, opening.start > start { past.opening = nil }
            return past
        }
    }

    struct Totals: Codable, Equatable {
        var net = 0.0, spent = 0.0, count = 0
        /// Far fewer entries than another device had: most likely the rest hasn't arrived from iCloud yet.
        /// - Parameter gone: how many of the other's were deleted since.
        func isFarShort(of other: Totals, but gone: Int = 0) -> Bool { Double(count + 3) < Double(other.count - max(0, gone)) * 0.8 }
    }

    /// How a month began: `Carry`, and what working it on needs besides.
    struct State: Codable, Equatable {
        var carry = Carry()
        /// The money itself, as an upper limit: in the account, and in the pots.
        var account = 0.0, inPots = 0.0
        /// Of balances kept up by hand (`kept`), what may include plan amounts still to come.
        var byHandLeft: [String: Double] = [:]
        var kept: [String] = []
        /// The part of each pot that was Net received here: free again if the pot goes. And what each pot has paid for.
        var fromNet: [String: Double] = [:], potPaid: [String: Double] = [:]
        var taxLine = ""
        /// Pots that ended, and the month they did. A line that has the name again is a new one: what the old one paid for isn't the new one's.
        var gone: [String: String] = [:]

        private var total: Double { carry.money + carry.unspent + carry.held.values.reduce(0, +) }
        /// What a balance says that isn't known to be there.
        private var beyond: Double { max(0, total - account - inPots) }
        /// A balance is taken at the person's word, so there's at least that much.
        /// (Pots that paid with each other's money and ran out took the rest from the account.)
        mutating func balance() { if inPots < 0 { account += inPots; inPots = 0 }; account = max(0, account); inPots += max(0, total - account - inPots) }

        private mutating func move(_ path: WritableKeyPath<State, [String: Double]>, _ name: String, to other: String?) {
            guard let value = self[keyPath: path].removeValue(forKey: name), let other else { return }
            self[keyPath: path][other, default: 0] += value
        }
        /// A pot's balance shows all that's in it: nothing the plan put there is still in the account.
        mutating func allIsShown(in name: String) {
            carry.stillShown[name] = nil
            guard let unmoved = carry.unmoved[name], unmoved > 0 else { return }
            let from = min(unmoved, max(0, account)); carry.unmoved[name] = 0; account -= from; inPots += from
        }
        /// A line has a new name.
        mutating func rename(_ name: String, to new: String) {
            guard name != new else { return }
            for path in [\State.carry.paidAhead, \.carry.held, \.carry.counted, \.carry.unmoved, \.carry.stillShown, \.carry.assigned, \.carry.over, \.byHandLeft, \.fromNet, \.potPaid] { move(path, name, to: new) }
            kept = kept.map { $0 == name ? new : $0 }; if taxLine == name { taxLine = new }
            if let month = gone.removeValue(forKey: name) { gone[new] = max(month, gone[new] ?? month) }
        }
        /// A line's entries are under another one now.
        mutating func entriesMoved(from name: String, to new: String) { move(\.carry.over, name, to: new) }
        /// A pot is gone, or isn't one any more.
        mutating func end(_ name: String, _ end: PotEnd, in month: String? = nil) {
            guard let held = carry.held[name] else { return }
            if let month { gone[name] = month }
            switch end {
            case .pot(let other):
                for path in [\State.carry.held, \.carry.counted, \.carry.unmoved, \.carry.stillShown, \.carry.assigned, \.byHandLeft, \.fromNet, \.potPaid] { move(path, name, to: other) }
                if kept.contains(name), !kept.contains(other) { kept.append(other) }
            case .free, .kept:
                let freed = max(0, min(held, fromNet[name] ?? 0, end == .free ? .infinity : carry.unmoved[name] ?? 0))
                carry.money = ((carry.money + freed) * 100).rounded() / 100; carry.freed += freed
                // (What the plan had for it and nothing moved is in the account already.)
                let there = min(held, max(0, carry.unmoved[name] ?? 0)); inPots -= held - there; account += freed - there
                carry.paidWithin += max(0, potPaid[name] ?? 0)      // a refund of what it paid for comes back to Net
                for path in [\State.carry.held, \.carry.counted, \.carry.unmoved, \.carry.stillShown, \.carry.assigned, \.byHandLeft, \.fromNet, \.potPaid] { move(path, name, to: nil) }
            }
            kept.removeAll { $0 == name }; balance()
        }

        /// This, with what came in and went out in earlier months since, when more can't be told.
        func adding(_ now: Totals, since then: Totals) -> State {
            let change = (now.net - then.net) - (now.spent - then.spent)
            guard abs(change) > 0.005 else { return self }
            var state = self; state.account = max(0, account + change)
            var gone = max(0, -change)
            func less(_ value: inout Double) { let part = min(gone, max(0, value)); value = ((value - part) * 100).rounded() / 100; gone -= part }
            if change > 0 { state.carry.money = ((carry.money + change) * 100).rounded() / 100 } else { less(&state.carry.unspent); less(&state.carry.money) }
            return state
        }
        /// This, with what edits made on another device did, from the same beginning. What both took out of a fund was there only once: it's where
        /// this has it.
        func adding(edits: State, since base: State) -> State {
            var edits = edits, twice = 0.0
            for (name, had) in base.carry.held where name != taxLine { twice += max(0, had - (carry.held[name] ?? 0) - (edits.carry.held[name] ?? 0)) }
            let freed = min(twice, max(0, edits.carry.money - base.carry.money))
            edits.carry.money -= freed; edits.account -= freed; edits.carry.freed = max(0, edits.carry.freed - freed); edits.inPots += twice; twice -= freed
            for name in edits.carry.held.keys.sorted() where twice > 0.005 {
                let part = min(twice, max(0, (edits.carry.held[name] ?? 0) - (base.carry.held[name] ?? 0))); edits.carry.held[name, default: 0] -= part; edits.inPots -= part; twice -= part
            }
            var both = adding(edits, since: base); both.carry.freed = carry.freed + max(0, edits.carry.freed - base.carry.freed)
            return both
        }
        /// This, with what changed in the records of earlier months since.
        func adding(_ now: State, since then: State) -> State {
            guard now != then else { return self }
            var state = self; state.kept = kept == then.kept ? now.kept : Set(kept + now.kept).sorted()
            state.gone = gone.merging(now.gone, uniquingKeysWith: max)
            for path in [\State.carry.money, \.carry.unspent, \.carry.paidOver, \.carry.paidWithin, \.account, \.inPots] {
                state[keyPath: path] = abs(self[keyPath: path] - then[keyPath: path]) < 0.005 ? now[keyPath: path] : max(0, self[keyPath: path] + now[keyPath: path] - then[keyPath: path])
            }
            for path in [\State.carry.paidAhead, \.carry.held, \.carry.counted, \.carry.unmoved, \.carry.stillShown, \.carry.assigned, \.carry.over, \.byHandLeft, \.fromNet, \.potPaid] {
                for name in Set(now[keyPath: path].keys).union(then[keyPath: path].keys) {
                    let change = (now[keyPath: path][name] ?? 0) - (then[keyPath: path][name] ?? 0)
                    guard abs(change) > 0.005 else { continue }
                    let sum = (state[keyPath: path][name] ?? 0) + change; state[keyPath: path][name] = name == taxLine || abs((self[keyPath: path][name] ?? 0) - (then[keyPath: path][name] ?? 0)) < 0.005 ? sum : max(0, sum)
                }
            }
            // Never more than is there, beyond what a balance was taken at the person's word for: first what may have been spent anyway.
            var excess = max(0, state.beyond - max(beyond, now.beyond))
            func less(_ value: inout Double) { let gone = min(excess, max(0, value)); value -= gone; excess -= gone }
            less(&state.carry.unspent); less(&state.carry.money)
            for name in state.carry.held.keys.sorted() { var held = state.carry.held[name] ?? 0; less(&held); state.carry.held[name] = held }
            state.carry.money = (state.carry.money * 100).rounded() / 100; state.carry.unspent = (state.carry.unspent * 100).rounded() / 100
            return state
        }
    }

    /// How the month the plan was edited in had begun, worked out before the edit. Months are followed from here on, so no edit can change
    /// what earlier ones left over, whatever was renamed, merged, deleted or made a different kind of line.
    struct Checkpoint: Codable, Equatable {
        /// "2026-11"
        var month: String
        var state: State
        /// What the earlier months came to by their records right after the edit. A purchase, Net or refund recorded there later changes
        /// that, and `state` by as much. Nil: too long ago to follow.
        var records: State?
        /// The plan `records` was worked out by. If it's another now, the two can't be compared: it was edited on a device that hadn't heard of
        /// this, or part of it hasn't arrived from iCloud yet. Then only `totals` can.
        var plan: [String]? = nil
        /// Nil: while the edit is being worked out, nothing has changed since.
        var totals: Totals?
        /// The lines there were.
        var lines: [String] = []
        /// `Records.counts` right after the edit.
        var counts: [String: Int]?
        /// `Records.deleted(before:)` right after the edit.
        var deleted: [String: Int] = [:]
        /// How the month began before it was edited, and by each edit since: `state` and the rest, as the edit left them. What two devices
        /// both have is told apart by these from what only one of them did.
        var steps: [Step] = []
        /// Edits that led here whose steps aren't kept any more.
        var dropped: [String] = []
        /// `Records.own` right after the edit, and when each balance had been typed.
        var own: [String: Double] = [:]
        var typedAt: [String: Date] = [:]
        /// Of each fund's purchases before the month, what its balance came down for, by month.
        var fundPaid: [String: [String: Double]] = [:]
        /// `own` and `typedAt` as `records` was worked out by, if another device's edits have been added to them since (`adding`).
        var ownThen: [String: Double]?
        var typedThen: [String: Date]?
        /// This month's plan before its first edit and after each since, by the edit's name in `steps`, and what each line had spent this month
        /// by the last. Another device can tell by these whether everything that goes with an edit has arrived.
        var plans: [Plan] = []
        var spent: [String: Double] = [:]

        struct Plan: Codable, Equatable {
            struct Line: Codable, Equatable { var name: String, kind: String, amount: Double }
            var edit: String
            /// By the line's id.
            var lines: [String: Line]
        }

        struct Step: Codable, Equatable {
            /// The edits that led here: the last one, and any after it that changed none of this. "" is the beginning.
            var edits: [String]
            var state: State
            var own: [String: Double] = [:]
            var typedAt: [String: Date] = [:]
        }
        /// Whether this month's plan here is what these edits, none of which knew of the others, came to together: each line as the one that
        /// changed it, since the last edit they all had, left it. Otherwise part of them is still on its way.
        static func haveArrived(_ edits: [Checkpoint], plan here: [String: Plan.Line]) -> Bool {
            var changes: [(was: [String: Plan.Line], now: [String: Plan.Line])] = []
            for (index, edit) in edits.enumerated() {
                let others = edits.indices.filter { $0 != index }.map { edits[$0].edits }
                guard let now = edit.plans.last, now.edit == edit.steps.last?.edits.last, let was = edit.plans.last(where: { plan in others.allSatisfy { $0.contains(plan.edit) } }) else { return false }
                changes.append((was.lines, now.lines))
            }
            return Set(changes.flatMap { Array($0.now.keys) + Array($0.was.keys) }).allSatisfy { id in
                let left = changes.compactMap { change in change.now[id].map { (was: change.was[id], now: $0) } }, deleted = changes.contains { $0.was[id] != nil && $0.now[id] == nil }
                // (One of two copies of a line is dropped without an edit.)
                guard let line = here[id] else { return deleted || left.allSatisfy { gone in here.values.contains { $0.name == gone.now.name } } }
                func isAsLeft<Value: Equatable>(_ value: KeyPath<Plan.Line, Value>) -> Bool {
                    let changed = left.filter { $0.was?[keyPath: value] != $0.now[keyPath: value] }
                    return (changed.isEmpty ? left : changed).contains { $0.now[keyPath: value] == line[keyPath: value] }
                }
                return !deleted && isAsLeft(\.name) && isAsLeft(\.kind) && isAsLeft(\.amount)
            }
        }
        /// Notes this month's plan after an edit. (Two devices' edits, put together, are one that both know by the same name.)
        mutating func note(_ lines: [String: Plan.Line], after edit: String?) {
            guard let edit, plans.last?.edit != edit else { return }
            plans.append(Plan(edit: edit, lines: lines))
            while plans.count > Self.stepsKept { plans.remove(at: 1) }
        }
        static let stepsKept = 32
        private var edits: Set<String> { Set(steps.flatMap(\.edits) + dropped) }
        /// Whether this was made on a device that had `other`, or an edit after it.
        func knows(_ other: Checkpoint) -> Bool { other.steps.last?.edits.last.map(edits.contains) ?? true }
        /// Notes an edit that led to what's here now.
        mutating func step(_ edit: String) {
            let now = Step(edits: [edit], state: state, own: own, typedAt: typedAt)
            if let last = steps.last, last.state == now.state, last.own == now.own, last.typedAt == now.typedAt { steps[steps.count - 1].edits.append(edit) } else { steps.append(now) }
            while steps.count > Self.stepsKept { dropped += steps.remove(at: 1).edits }
        }
        /// Two devices edited the plan in the same month, neither knowing of the other's last edit: what both did.
        func adding(_ other: Checkpoint) -> Checkpoint {
            let mine = edits, theirs = other.edits
            guard let last = other.steps.last?.edits.last, !mine.contains(last) else { return self }
            guard let own = steps.last?.edits.last, !theirs.contains(own) else { return other }     // made from this one
            // The newest both have. If one doesn't keep that step any more, the other may; if neither does, the oldest that came after it.
            func newest(_ steps: [Step], known: Set<String>) -> Int { steps.lastIndex { !known.isDisjoint(with: $0.edits) } ?? 0 }
            let theirBase = newest(other.steps, known: mine), myBase = newest(steps, known: theirs)
            let base = theirBase > 0 ? other.steps[theirBase] : myBase > 0 ? steps[myBase] : !Set(dropped).isDisjoint(with: other.dropped) && other.steps.count > 1 ? other.steps[1] : other.steps[0]
            var both = combined(with: other, since: base); both.dropped += other.dropped.filter { !mine.contains($0) }
            both.plans += other.plans.filter { plan in !both.plans.contains { $0.edit == plan.edit } }
            for step in other.steps {
                if let index = both.steps.firstIndex(where: { !Set($0.edits).isDisjoint(with: step.edits) }) { both.steps[index].edits += step.edits.filter { !mine.contains($0) } } else if !dropped.contains(where: step.edits.contains) { both.steps.append(step) }
            }
            both.step([own, last].sorted().joined(separator: "+"))      // the same on every device that has both
            return both
        }
        private func combined(with other: Checkpoint, since base: Step) -> Checkpoint {
            var both = self; both.ownThen = ownThen ?? own; both.typedThen = typedThen ?? typedAt; both.state = state.adding(edits: other.state, since: base.state)
            let ended = base.own.filter { own[$0.key] == nil && other.own[$0.key] == nil }
            // What both put in another fund, as far as it's still in one here: this has it, wherever it went from there.
            var twice = max(0, ended.values.reduce(0) { $0 + max(0, $1) } - max(0, base.own.values.reduce(0, +) - own.values.reduce(0, +)))
            for name in Set(base.own.keys).union(other.own.keys).sorted() {
                guard let now = other.own[name] else { both.own[name] = nil; both.typedAt[name] = nil; continue }
                // Both put the same fund in this one: its balance came along once.
                let mine = (own[name] ?? 0) - (base.own[name] ?? 0), theirs = now - (base.own[name] ?? 0)
                if !ended.isEmpty, abs(mine - theirs) < 0.005 { twice -= max(0, theirs); continue }
                let part = min(max(0, twice), max(0, theirs)); twice -= part
                both.own[name, default: 0] += theirs - part
            }
            for (name, at) in other.typedAt where base.typedAt[name] != at { both.typedAt[name] = max(at, both.typedAt[name] ?? at) }
            return both
        }
        /// Whether far fewer entries are here than when the plan was edited, not counting those deleted since.
        func isFarShort(_ totals: Totals, deleted now: [String: Int]) -> Bool { totals.isFarShort(of: self.totals ?? .init(), but: now.values.reduce(0, +) - deleted.values.reduce(0, +)) }
        /// A line's entries are all somewhere else than when the plan was edited here, or under a name that's no line's: another device moved them
        /// with a line it renamed or deleted. The months can't be worked out again from them.
        func wereEntriesMoved(_ records: Records, _ calendar: Calendar) -> Bool {
            guard let counts else { return false }
            let now = records.counts(before: month, calendar: calendar), known = Set((records.lines + records.removed).map(\.name)), gone = records.deleted(before: month)
            func since(_ name: String) -> Int { max(0, (gone[name] ?? 0) - (deleted[name] ?? 0)) }
            // (Deleted under a name that nothing had then: a line's that another device renamed.)
            let renamed = gone.keys.filter { counts[$0] == nil }.reduce(0) { $0 + since($1) }
            return counts.contains { $0.value - since($0.key) - renamed > 2 && now[$0.key] == nil } || now.keys.contains { counts[$0] == nil && !known.contains($0) }
        }
    }

    /// The last edit up to `now`, and how its month began.
    /// - Parameter asStep: on the way to a newer one, that's being made. It has to come to the same as when the newer one is read.
    static func latest(_ checkpoints: [Checkpoint], _ records: Records, _ ended: (String) -> PotEnd, _ now: Date, _ calendar: Calendar, asStep: Bool = false) -> (point: Checkpoint, state: State)? {
        let key = calendar.monthKey(for: now)
        var last: (point: Checkpoint, state: State)?
        // Before the first Net there was nothing to keep.
        guard let first = (records.opening?.start ?? records.nets.map(\.date).min()).map({ calendar.monthKey(for: $0) }) else { return nil }
        let points = checkpoints.filter { $0.month <= key && $0.month > first }.sorted { $0.month < $1.month }
        guard !points.isEmpty else { return nil }
        var records = records; records.entries = records.entries.matchingRefunds(calendar: calendar)
        for point in points {
            // (An older one was only ever a step to the next, by whatever plan.)
            let comparable = asStep || point.month != points.last?.month || (point.plan == records.plan(before: point.month, ended: ended) && !point.wereEntriesMoved(records, calendar))
            guard comparable else { last = (point, point.totals.map { point.state.adding(records.totals(before: point.month, calendar: calendar), since: $0) } ?? point.state); continue }
            last = (point, point.records.map { point.state.adding(earlier(point, records, from: last, ended, calendar), since: $0) } ?? point.state)
        }
        return last
    }
    /// What the months before a checkpoint come to by their records, with the funds' balances as they were then.
    private static func earlier(_ point: Checkpoint, _ records: Records, from last: (point: Checkpoint, state: State)?, _ ended: (String) -> PotEnd, _ calendar: Calendar) -> State {
        guard let start = calendar.startOfMonth(key: point.month) else { return State() }
        var past = records.before(point.month, since: last?.point.month, calendar: calendar)
        past.balances = Dictionary(past.lines.map { ($0.name, max(0, ((point.ownThen ?? point.own)[$0.name] ?? 0) + past.recorded($0.name))) }, uniquingKeysWith: { a, _ in a })
        past.balancesAt = (point.typedThen ?? point.typedAt).mapValues { min($0, start) }; past.fundPaid = point.fundPaid
        return follow(past, from: last, ended: ended, now: start, calendar: calendar).start
    }
    /// How this month began: what a checkpoint keeps when the plan is about to be edited.
    static func start(_ records: Records, checkpoints: [Checkpoint], ended: (String) -> PotEnd, now: Date, calendar: Calendar = .books) -> State {
        follow(records, from: latest(checkpoints, records, ended, now, calendar), ended: ended, now: now, calendar: calendar).start
    }
    /// How many edits (of a month each) are followed one by one.
    static let checkpointsKept = 24
    /// The checkpoints with this month's in place, right after the edit. `state` is how the month began, by the plan as it is now.
    /// - Parameter steps: how it began before the edit, and by the edits before it.
    static func keeping(_ state: State, steps: [Checkpoint.Step] = [], in checkpoints: [Checkpoint], _ records: Records, ended: (String) -> PotEnd, now: Date, calendar: Calendar = .books) -> [Checkpoint] {
        let key = calendar.monthKey(for: now), before = checkpoints.filter { $0.month < key }.sorted { $0.month < $1.month }
        var point = Checkpoint(month: key, state: state, own: records.own(since: key), typedAt: records.balancesAt)
        point.fundPaid = records.fundPaid.mapValues { $0.filter { $0.key < key } }.filter { !$0.value.isEmpty }
        point.plan = records.plan(before: key, ended: ended); point.totals = records.totals(before: key, calendar: calendar); point.lines = records.lines.map(\.name)
        point.counts = records.counts(before: key, calendar: calendar); point.deleted = records.deleted(before: key); point.steps = steps
        if !steps.isEmpty { point.dropped = checkpoints.last { $0.month == key }?.dropped ?? [] }
        point.step(String(UUID().uuidString.prefix(12)))
        var records = records; records.entries = records.entries.matchingRefunds(calendar: calendar)      // before any are left out
        point.records = earlier(point, records, from: latest(before, records, ended, now, calendar, asStep: true), ended, calendar)
        var kept = before + [point]
        if kept.count > checkpointsKept { kept.removeFirst(kept.count - checkpointsKept); kept[0].records = nil }
        return kept
    }
}

// Something saved by an earlier version, without a field that came later, reads as if it had that field's usual value.
extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, _ usual: T) throws -> T { try decodeIfPresent(T.self, forKey: key) ?? usual }
}
extension NetCarry.Totals {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self); self.init()
        net = try c.value(.net, net); spent = try c.value(.spent, spent); count = try c.value(.count, count)
    }
}
extension NetCarry.State {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self); self.init()
        carry = try c.value(.carry, carry); account = try c.value(.account, account); inPots = try c.value(.inPots, inPots); byHandLeft = try c.value(.byHandLeft, byHandLeft)
        kept = try c.value(.kept, kept); fromNet = try c.value(.fromNet, fromNet); potPaid = try c.value(.potPaid, potPaid); taxLine = try c.value(.taxLine, taxLine); gone = try c.value(.gone, gone)
    }
}
extension NetCarry.Checkpoint.Step {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self); self.init(edits: try c.decode([String].self, forKey: .edits), state: try c.decode(NetCarry.State.self, forKey: .state))
        own = try c.value(.own, own); typedAt = try c.value(.typedAt, typedAt)
    }
}
extension NetCarry.Checkpoint {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self); self.init(month: try c.decode(String.self, forKey: .month), state: try c.decode(NetCarry.State.self, forKey: .state))
        records = try c.decodeIfPresent(NetCarry.State.self, forKey: .records); plan = try c.decodeIfPresent([String].self, forKey: .plan); totals = try c.decodeIfPresent(NetCarry.Totals.self, forKey: .totals)
        lines = try c.value(.lines, lines); counts = try c.decodeIfPresent([String: Int].self, forKey: .counts); steps = try c.value(.steps, steps); dropped = try c.value(.dropped, dropped)
        own = try c.value(.own, own); typedAt = try c.value(.typedAt, typedAt); fundPaid = try c.value(.fundPaid, fundPaid)
        ownThen = try c.decodeIfPresent([String: Double].self, forKey: .ownThen); typedThen = try c.decodeIfPresent([String: Date].self, forKey: .typedThen)
        deleted = try c.value(.deleted, deleted); plans = try c.value(.plans, plans); spent = try c.value(.spent, spent)
    }
}
