import Foundation
import SwiftData

/// How a budget line behaves. Stored as `isFlexible` and `isFund`.
enum LineKind: String, CaseIterable, Identifiable {
    case everyday, fixed, fund
    var id: String { rawValue }
    var title: String { switch self { case .everyday: "Everyday spending"; case .fixed: "Bill or fixed amount"; case .fund: "Fund you save into" } }
    var detail: String {
        switch self {
        case .everyday: "Counts toward Safe to Spend."
        case .fixed: "Set aside before Safe to Spend is worked out. Give it a due day to see it under Bills."
        case .fund: "Builds up a balance for something later, like car repairs."
        }
    }
}

extension BudgetCategory {
    var kind: LineKind { isFund ? .fund : isFlexible ? .everyday : .fixed }
    var fundPaid: [String: Double] {
        get { fundPaidJSON.flatMap { try? JSONDecoder().decode([String: Double].self, from: Data($0.utf8)) } ?? [:] }
        set { fundPaidJSON = newValue.isEmpty ? nil : (try? JSONEncoder().encode(newValue)).map { String(decoding: $0, as: UTF8.self) } }
    }
}

/// Changes to the budget's own lines and goals. Entries, rules, assignments and settings refer to a line by its name, so a
/// rename or deletion is carried through all of them here, in one save. Saved month closes are finished workbooks and
/// are never touched.
@MainActor enum BudgetEditor {
    /// The debt planner's line, until the person renames it.
    static let debtLineName = "Debt payments"

    static func all<T: PersistentModel>(_ type: T.Type, _ context: ModelContext) -> [T] { (try? context.fetch(FetchDescriptor<T>())) ?? [] }

    /// Saves everything or nothing, so a failure can't leave half a rename behind.
    static func save(_ context: ModelContext) throws { do { try context.save() } catch { context.rollback(); throw error } }
    /// The same for a form: what went wrong, or nil. If it couldn't be saved nothing is kept, and the form stays open to say so.
    static func saveProblem(_ context: ModelContext) -> String? { do { try save(context); return nil } catch { return tryAgain } }
    /// (The system's own words for it are only codes.)
    static let tryAgain = "Nothing was changed. Check that this device has free storage, then try again."

    static func usesLine(_ tx: Transaction, _ name: String) -> Bool {
        !tx.isIncome && tx.ledgerScope == "personal" && (tx.category == name || PurchaseSplit.categories(tx.splitsJSON, scope: "personal").contains(name))
    }
    private static func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
    /// Assignments whose `target` is a line or goal name (not the everyday pot, and not a job).
    private static func namesLine(_ allocation: NetAllocation) -> Bool {
        allocation.kind != AllocationTarget.Kind.flexible.rawValue && !JobTaxSetAside.isDecision(allocation)
    }
    private static func isThisMonth(_ allocation: NetAllocation) -> Bool { allocation.monthKey == Calendar.books.monthKey(for: .now) }

    // MARK: The plan in months gone by

    /// Call before changing a line's amount, kind or due day: months before this one keep what it was (`PlanLine.past`). A line first
    /// added this month is still being set up, and has nothing to keep.
    static func keepPast(of line: BudgetCategory, now: Date = .now) {
        line.pastPlansJSON = pastPlans(of: line, now: now).stored
    }
    private static func pastPlans(of line: BudgetCategory, now: Date = .now) -> [PastPlan] {
        let calendar = Calendar.books, month = calendar.startOfMonth(for: now), plan = line.planLine
        guard line.createdAt < month, let last = lastMonth(now), (plan.past.last?.through ?? "") < last else { return plan.past }
        return plan.past + [PastPlan(through: last, line: plan)]
    }
    private static func lastMonth(_ now: Date) -> String? {
        let calendar = Calendar.books
        return calendar.date(byAdding: .month, value: -1, to: calendar.startOfMonth(for: now)).map { calendar.monthKey(for: $0) }
    }
    /// A line added to a budget that was already in use: earlier months' plans didn't have it. Call after its amount and kind are set.
    static func startPlan(of line: BudgetCategory, in context: ModelContext, now: Date = .now) {
        let month = Calendar.books.startOfMonth(for: now)
        guard let last = lastMonth(now), all(BudgetCategory.self, context).contains(where: { $0.id != line.id && $0.createdAt < month }) || all(LineChange.self, context).contains(where: { $0.pastPlansJSON != nil }) else { return }
        line.pastPlansJSON = [PastPlan(through: last, line: line.planLine, limit: 0)].stored
    }
    /// A line's purchases and refunds in the months `plan` covers, by day. Not those it only took over from a line deleted earlier.
    private static func entriesByDay(_ name: String, in plan: [PastPlan], _ context: ModelContext) -> [String: [Double]] {
        guard let last = plan.last?.through else { return [:] }
        let calendar = Calendar.books
        let mine = plannedEntries(context).filter { entry in
            entry.isPersonalExpense && same(entry.category, name) && calendar.monthKey(for: entry.date) <= last
        }
        return Dictionary(grouping: mine) { calendar.dayKey(for: $0.date) }.mapValues { rows in
            // `asPlanned` may have a refund in parts: one figure for the day.
            let refunds = rows.filter { $0.amount < 0 }.total
            return (rows.map(\.amount).filter { $0 > 0 } + (refunds < 0 ? [refunds] : [])).map { ($0 * 100).rounded() / 100 }.sorted()
        }
    }
    /// A name is in use again: what used to be known about it no longer applies. Names that led there go on to where it led.
    /// A deleted line of that name stays in the months it was in, under a name of its own.
    static func forget(_ kind: LineChangeInfo.Kind, _ name: String, in context: ModelContext) {
        let changes = all(LineChange.self, context).filter { $0.kind == kind.rawValue }, gone = changes.filter { same($0.fromName, name) }.sorted { $0.changedAt < $1.changedAt }
        if let newest = gone.last, let next = newest.toName {
            for change in changes where change.toName.map({ same($0, name) }) == true && change.changedAt <= newest.changedAt && !same(change.fromName, name) {
                if same(change.fromName, next) { context.delete(change) } else { change.toName = next }
            }
        }
        let kept = kind == .line ? gone.planned : nil
        for change in gone where change !== kept { context.delete(change) }
        guard let kept else { return }
        let plan = [PastPlan](stored: kept.pastPlansJSON), used = Set(all(LineChange.self, context).map { $0.fromName.lowercased() } + all(BudgetCategory.self, context).map { $0.name.lowercased() })
        if kept.toName == nil { kept.movedEntries = entriesByDay(name, in: plan, context); kept.toName = name }     // its entries are the new line's now
        kept.fromName = nameOfItsOwn(kept.fromName, until: plan.last?.through ?? "", used: used)
        for allocation in all(NetAllocation.self, context) where !isThisMonth(allocation) && paidForALine(allocation) && same(allocation.target, name) { allocation.target = kept.fromName }
    }
    private static func nameOfItsOwn(_ name: String, until month: String, used: Set<String>) -> String {
        let own = "\(name) (until \(month))"
        return (1...).lazy.map { $0 == 1 ? own : "\(own) \($0)" }.first { !used.contains($0.lowercased()) } ?? own
    }
    /// Makes a change to the plan. How this month began is worked out first and kept with it (`NetCarry.Checkpoint`), so whatever the change
    /// does to the lines, earlier months still left what they left, and a fund's money is still somewhere: in the fund it moved to, in the
    /// goal of its name, or free to assign. Every edit of a line goes through here. (A budget still being set up this month has no past.)
    static func edit(in context: ModelContext, now: Date = .now, _ edits: () -> Void) {
        let month = Calendar.books.startOfMonth(for: now), planned = needs(context, now)
        func change() { edits(); freeWhatDoesNotFit(since: planned, in: context, now: now) }
        guard !isEditing, all(BudgetCategory.self, context).contains(where: { $0.createdAt < month }) || all(LineChange.self, context).contains(where: { $0.pastPlansJSON != nil || $0.checkpointJSON != nil }) else { return change() }
        isEditing = true; defer { isEditing = false }
        _ = freeWhatBothMoved(all(LineChange.self, context), in: context, now: now)     // after this edit, nobody can tell
        struct Was { var name: String, isFund: Bool }
        let (before, points, ended) = facts(context, now), key = Calendar.books.monthKey(for: now)
        // Part of the budget is still on its way from iCloud: what the other device worked out stands, and this edit is applied to it.
        if let last = points.last(where: { $0.month <= key }), isArriving(last, before, context) { return change() }
        let state = NetCarry.start(before, checkpoints: points, ended: ended, now: now)
        let was = Dictionary(all(BudgetCategory.self, context).map { ($0.id, Was(name: $0.name, isFund: $0.isFund)) }, uniquingKeysWith: { a, _ in a })
        // What each edit did is kept apart from how the month began, for when another device edits it as well.
        var steps = [NetCarry.Checkpoint.Step(edits: [""], state: state, own: before.own(since: key), typedAt: before.balancesAt)]
        if let known = points.last(where: { $0.month == key }), !known.steps.isEmpty { steps = known.steps.map { var step = $0; step.state = step.state.adding(state, since: known.state); return step } }
        var noted = points.last { $0.month == key && !$0.plans.isEmpty } ?? NetCarry.Checkpoint(month: key, state: state)
        noted.note(thisMonthsPlan(context), after: noted.steps.last?.edits.last ?? "")
        change()
        let (after, _, endedNow) = facts(context, now), lines = all(BudgetCategory.self, context), history = all(LineChange.self, context).history()
        var begun = NetCarry.Checkpoint(month: key, state: state, own: before.own(since: key), typedAt: before.balancesAt)
        for line in lines {
            guard let was = was[line.id], was.name != line.name else { continue }
            begun.state.rename(was.name, to: line.name)
            if let own = begun.own.removeValue(forKey: was.name) { begun.own[line.name] = own }
            if let at = begun.typedAt.removeValue(forKey: was.name) { begun.typedAt[line.name] = at }
        }
        let gone = was.filter { id, _ in !lines.contains { $0.id == id } }.map(\.value.name).sorted()
        for name in gone {
            if let to = history.current(name), let line = lines.first(where: { same($0.name, to) }) { begun.state.entriesMoved(from: name, to: line.isFlexible ? NetAllocator.flexibleName : line.name) }
        }
        // Where a deleted fund's balance went is in the other's now: not something new.
        if !gone.isEmpty {
            // If the balances were brought up to date for that, they have what the plan had put in either fund, too.
            // (And this month's refunds: `follow` adds those itself.)
            let raised = after.balancesAt.filter { abs($0.value.timeIntervalSince(before.balancesAt[$0.key] ?? .distantPast)) > 1 }.keys
            for name in raised { for name in [name] + gone.filter({ endedNow($0) == .pot(name) }) { begun.state.allIsShown(in: name) } }
            begun.own = after.own(since: key); begun.typedAt = after.balancesAt
        }
        for line in lines where was[line.id]?.isFund == true && !line.isFund && endedNow(line.name) == .free {
            // What's left with the line, if it's ever a fund again, is what wasn't freed.
            let held = begun.state.carry.held[line.name] ?? 0
            line.fundBalance = ((max(0, held - max(0, begun.state.fromNet[line.name] ?? 0))) * 100).rounded() / 100; line.fundBalanceDate = nil; line.fundPaid = [:]
        }
        let start = NetCarry.start(after, checkpoints: points.filter { $0.month < key } + [begun], ended: endedNow, now: now)
        let kept = NetCarry.keeping(start, steps: steps, in: points, after, ended: endedNow, now: now), records = all(LineChange.self, context).filter { $0.kind == LineChangeInfo.Kind.month.rawValue }
        for record in records where record.fromName == key || !kept.contains(where: { $0.month == record.fromName }) { context.delete(record) }
        for point in kept where point.month == key || !points.contains(point) {
            for record in records where record.fromName == point.month { context.delete(record) }
            var point = point
            if point.month == key {
                point.plans = noted.plans; point.note(thisMonthsPlan(context), after: point.steps.last?.edits.last)
                point.spent = Dictionary(lines.map { ($0.id.uuidString, spentThisMonth([$0.name], context, now)) }, uniquingKeysWith: max).filter { $0.value > 0 }
            }
            let record = LineChange(kind: .month, from: point.month, to: nil, removed: false); record.checkpoint = point; context.insert(record)
        }
    }
    private static var isEditing = false
    private static func thisMonthsPlan(_ context: ModelContext) -> [String: NetCarry.Checkpoint.Plan.Line] {
        Dictionary(all(BudgetCategory.self, context).map { ($0.id.uuidString, .init(name: $0.name, kind: "\($0.kind)", amount: $0.monthlyLimit)) }, uniquingKeysWith: { a, _ in a })
    }
    /// What the lines Net is assigned to without a fund holding it need this month, by the plan or by what was spent if that's more: each bill,
    /// and the everyday lines together.
    private static func needs(_ context: ModelContext, _ now: Date) -> (bills: [UUID: Double], everyday: Double) {
        let lines = all(BudgetCategory.self, context), everyday = lines.filter(\.isFlexible)
        return (Dictionary(lines.filter { !$0.isFlexible && !$0.isFund }.map { ($0.id, max($0.monthlyLimit, spentThisMonth([$0.name], context, now))) }, uniquingKeysWith: +),
                max(everyday.reduce(0) { $0 + $1.monthlyLimit }, spentThisMonth(everyday.map(\.name), context, now)))
    }
    /// Spent on these lines this month.
    private static func spentThisMonth(_ names: [String], _ context: ModelContext, _ now: Date) -> Double {
        // A refund of an earlier month's purchase came back as money to assign: this month's were paid all the same.
        let month = Calendar.books.startOfMonth(for: now)
        return max(0, all(Transaction.self, context).ledgerEntries.matchingRefunds(calendar: .books).filter { $0.isPersonalExpense && names.contains($0.category) && Calendar.books.isSameMonth($0.date, now) && !$0.undoesPurchase(before: month) }.total)
    }
    /// Takes `amount` off assignments, the newest first: it's free to assign again.
    private static func free(_ amount: Double, from allocations: [NetAllocation], in context: ModelContext) {
        var left = (amount * 100).rounded() / 100
        for allocation in allocations.sorted(by: { ($0.date, $0.id.uuidString) > ($1.date, $1.id.uuidString) }) where left > 0.005 {
            let part = min(left, allocation.amount); left -= part
            if allocation.amount - part < 0.005 { context.delete(allocation) } else { allocation.amount = ((allocation.amount - part) * 100).rounded() / 100 }
        }
    }
    /// Of `moved`, assigned to a deleted bill until now, what the line that took over its purchases has no use for.
    private static func freeWhatDoesNotFit(_ moved: Double, in line: BudgetCategory, context: ModelContext) {
        let all = all(NetAllocation.self, context).filter { isThisMonth($0) && !$0.isDeleted }, everyday = Self.all(BudgetCategory.self, context).filter(\.isFlexible)
        let mine = all.filter { line.isFlexible ? $0.kind == AllocationTarget.Kind.flexible.rawValue : (isTaxLine(line, context) ? $0.kind == AllocationTarget.Kind.tax.rawValue : paidForALine($0)) && $0.target == line.name }
        let limit = line.isFlexible ? everyday.reduce(0) { $0 + $1.monthlyLimit } : line.monthlyLimit, spent = spentThisMonth(line.isFlexible ? everyday.map(\.name) : [line.name], context, .now)
        free(min(moved, mine.reduce(0) { $0 + $1.amount } - max(limit, spent)), from: mine, in: context)
    }
    /// Net assigned this month to a line that needs less now would count as used. As far as it wasn't spent, it's free to assign again.
    private static func freeWhatDoesNotFit(since was: (bills: [UUID: Double], everyday: Double), in context: ModelContext, now: Date) {
        let mine = all(NetAllocation.self, context).filter { isThisMonth($0) && !$0.isDeleted }, needed = needs(context, now)
        func fit(_ allocations: [NetAllocation], was: Double, now need: Double) {
            guard was - need > 0.005, !allocations.isEmpty else { return }
            free(min(was - need, allocations.reduce(0) { $0 + $1.amount } - need), from: allocations, in: context)
        }
        for line in all(BudgetCategory.self, context) {
            guard let before = was.bills[line.id], let need = needed.bills[line.id] else { continue }
            fit(mine.filter { paidForALine($0) && $0.target == line.name }, was: before, now: need)
        }
        fit(mine.filter { $0.kind == AllocationTarget.Kind.flexible.rawValue }, was: was.everyday, now: needed.everyday)
    }
    /// Entries the person is deleting from earlier months. Noted, so that every device can tell them from ones still on their way from iCloud.
    static func deleting(_ entries: [Transaction], in context: ModelContext, now: Date = .now) {
        let month = Calendar.books.startOfMonth(for: now)
        for (key, gone) in Dictionary(grouping: entries.ledgerEntries.asPlanned(all(LineChange.self, context).deletedLines()).filter { $0.date < month }, by: { Calendar.books.monthKey(for: $0.date) }) {
            let record = LineChange(kind: .entries, from: key, to: nil, removed: true); record.movedEntries = Dictionary(gone.map { ($0.category, [1.0]) }, uniquingKeysWith: +); context.insert(record)
        }
    }
    /// Whether another device had lines, or many entries, that aren't here. (A line that was renamed or deleted has a record of it.)
    private static func isArriving(_ point: NetCarry.Checkpoint, _ records: NetCarry.Records, _ context: ModelContext) -> Bool {
        let changes = all(LineChange.self, context).filter { $0.kind == LineChangeInfo.Kind.line.rawValue }
        return point.isFarShort(records.totals(before: point.month, calendar: .books), deleted: records.deleted(before: point.month))
            || point.lines.contains { name in !records.lines.contains { same($0.name, name) } && !changes.contains { same($0.fromName, name) } }
    }
    /// Everything `NetCarry` goes by, as it is now.
    private static func facts(_ context: ModelContext, _ now: Date) -> (NetCarry.Records, [NetCarry.Checkpoint], (String) -> PotEnd) {
        let lines = all(BudgetCategory.self, context), changes = all(LineChange.self, context)
        return (NetAssignment.records(entries: all(Transaction.self, context).ledgerEntries, categories: lines, allocations: all(NetAllocation.self, context), taxPayments: all(EstimatedTaxPayment.self, context),
                                      settings: FinanceSettings.pick(all(FinanceSettings.self, context)), deleted: changes.deletedLines(), gone: changes.deletedEntries, now: now),
                changes.checkpoints, changes.potEnds(lines: lines.map(\.planLine), goals: all(SavingsGoal.self, context).map(\.name)))
    }
    /// What was put in a fund: Net, or an earlier month's leftover.
    private static func putInFund(_ allocation: NetAllocation, _ name: String) -> Bool {
        [AllocationTarget.Kind.fund.rawValue, AllocationTarget.Kind.extra.rawValue, AllocationKinds.rollover].contains(allocation.kind) && same(allocation.target, name)
    }
    private static func isTaxLine(_ line: BudgetCategory, _ context: ModelContext) -> Bool { FinanceSettings.pick(all(FinanceSettings.self, context)).map { same($0.taxLineName, line.name) } ?? false }
    private static func paidForALine(_ allocation: NetAllocation) -> Bool { [AllocationTarget.Kind.bill.rawValue, AllocationTarget.Kind.planned.rawValue].contains(allocation.kind) }
    /// A new line takes over whatever is still saved under its name, however that was capitalized.
    static func takeName(_ name: String, in context: ModelContext) {
        forget(.line, name, in: context)
        let used = Set(all(Transaction.self, context).filter { !$0.isIncome && $0.ledgerScope == "personal" }.flatMap { $0.splitParts.map(\.category) } + all(MerchantRule.self, context).filter { $0.scope == "personal" }.map(\.category))
        for other in used where same(other, name) && other != name { moveEntries(from: other, to: name, in: context) }
    }
    /// - Parameter past: what a deleted line planned. moved: the entries it had then that go to `new`.
    @discardableResult private static func record(_ kind: LineChangeInfo.Kind, from old: String, to new: String?, removed: Bool, past: [PastPlan] = [], moved: [String: [Double]] = [:], in context: ModelContext) -> LineChange? {
        if let new, !removed { forget(kind, new, in: context) }
        if let new, same(old, new) { return nil }     // only the capitals changed
        forget(kind, old, in: context)
        let change = LineChange(kind: kind, from: old, to: new, removed: removed)
        change.pastPlansJSON = past.stored; change.movedEntries = moved
        context.insert(change)
        return change
    }

    /// Every entry, under the line it was made for. A fund didn't pay for those it only took over from a deleted bill.
    private static func plannedEntries(_ context: ModelContext) -> [LedgerEntry] { all(Transaction.self, context).ledgerEntries.asPlanned(all(LineChange.self, context).deletedLines()) }

    // MARK: Lines

    static func rename(_ line: BudgetCategory, to name: String, in context: ModelContext) {
        let new = BudgetNames.clean(name)
        guard !new.isEmpty, new != line.name else { return }
        edit(in: context) { renamed(line, to: new, in: context) }
    }
    private static func renamed(_ line: BudgetCategory, to new: String, in context: ModelContext) {
        let old = line.name
        if line.isFund, let goal = all(SavingsGoal.self, context).first(where: { same($0.name, old) }) {
            // One pot of money under one name.
            record(.goal, from: goal.name, to: new, removed: false, in: context); goal.name = new; goal.addedByHand = true
        }
        // A deleted line's entries may still be under the new name. They're told apart before this line's join them.
        if !same(old, new) { forget(.line, new, in: context) }
        // The person's own from here on, even under another starter name: clean-up after a sync must not take it for a copy.
        line.name = new; line.addedByHand = true
        moveEntries(from: old, to: new, in: context)
        for allocation in all(NetAllocation.self, context) where namesLine(allocation) && allocation.target == old { allocation.target = new }
        for paycheck in all(Paycheck.self, context) where paycheck.assignedCategoryNames.contains(old) {
            paycheck.assignedCategoryNames = paycheck.assignedCategoryNames.map { $0 == old ? new : $0 }
        }
        for settings in all(FinanceSettings.self, context) {
            if same(settings.taxLineName, old) { settings.taxLineName = new }
            if same(settings.surplusTarget, old) { settings.surplusTarget = new }
        }
        record(.line, from: old, to: new, removed: false, in: context)
    }

    /// Entries (whole and split), remembered merchants and paused purchases.
    private static func moveEntries(from old: String, to new: String, in context: ModelContext) {
        for tx in all(Transaction.self, context) where usesLine(tx, old) {
            if tx.category == old { tx.category = new }
            if let split = tx.splitsJSON { tx.splitsJSON = PurchaseSplit.renaming(split, from: old, to: new) }
        }
        for rule in all(MerchantRule.self, context) where rule.scope == "personal" && rule.category == old { rule.category = new }
        for item in all(PauseItem.self, context) where item.category == old { item.category = new }
    }

    /// Why a line can't be deleted, or nil.
    static func deletionProblem(_ line: BudgetCategory, lines: [BudgetCategory], taxLineName: String) -> String? {
        if same(line.name, taxLineName) { return "Taxes uses this line for your tax reserve. To delete it, first choose another line under Today › Taxes › Tax reserve budget line." }
        if lines.count < 2 { return "This is the only line in your budget. Add another before deleting it." }
        return nil
    }

    /// - Parameter destination: takes the line's entries (and, from fund to fund, its balance). Nil: entries keep the
    ///   deleted line's name, so they still read the way they were recorded.
    static func delete(_ line: BudgetCategory, movingTo destination: BudgetCategory?, in context: ModelContext) {
        edit(in: context) { deleted(line, movingTo: destination, in: context) }
    }
    /// Before one fund becomes part of another. Its purchases come along, and go by when the other's balance was typed. If that wouldn't be
    /// true of all of them, both balances are made to show what's in each fund now, worked out a month at a time (`NetCarry`).
    private static func bringUpToDate(_ line: BudgetCategory, _ other: BudgetCategory, in context: ModelContext) {
        // Whoever typed one of the balances didn't vouch for the other.
        let partly = [line, other].contains { ($0.fundBalanceDate == nil && $0.fundBalance > 0.005) || FundBalance.isPartlyTyped($0.fundBalanceDate) }
        defer { if partly { other.fundBalanceDate = other.fundBalanceDate.map(FundBalance.partlyTyped) } }
        func isShown(_ entry: LedgerEntry, in fund: BudgetCategory) -> Bool { fund.fundBalanceDate.map { entry.date < $0 } ?? false }
        let calendar = Calendar.books, today = calendar.startOfDay(for: .now), tomorrow = calendar.endOfDay(for: .now), month = calendar.startOfMonth(for: .now), key = calendar.monthKey(for: .now)
        func purchases(of fund: BudgetCategory) -> [LedgerEntry] { let plan = fund.planLine; return fundEntries(fund, in: context).filter { $0.date < tomorrow && ($0.category != fund.name || plan.planned(in: calendar.monthKey(for: $0.date)).isFund) } }
        guard (partly && other.fundBalanceDate != nil) || purchases(of: line).contains(where: { isShown($0, in: line) != isShown($0, in: other) }) else { return }
        let carry = NetAssignment.carry(in: context), lines = all(BudgetCategory.self, context), goals = all(SavingsGoal.self, context), saves = [AllocationTarget.Kind.fund.rawValue, AllocationTarget.Kind.extra.rawValue]
        var short = 0.0
        for fund in [line, other] {
            let name = fund.name, mine = purchases(of: fund), unseen = mine.filter { !isShown($0, in: fund) }
            let put = all(NetAllocation.self, context).filter { isThisMonth($0) && saves.contains($0.kind) && $0.target == name }.reduce(0) { $0 + $1.amount }
            let recent = mine.filter { $0.date >= month && !$0.undoesPurchase(before: month) }, refunded = carry.refunded[name] ?? 0
            // What it paid of this month's purchases, and what that leaves in it.
            let pays = min(max(0, recent.total), max(0, (carry.canPay[name] ?? 0) + put)); short += max(0, recent.total) - pays
            guard !unseen.isEmpty else { continue }
            let before = min(fund.fundPaid[key] ?? 0, recent.filter { $0.amount > 0 && isShown($0, in: fund) }.total)
            let most = fund.fundBalance + (carry.unmoved[name] ?? 0) - unseen.filter { $0.amount < 0 }.total, least = max(0, fund.fundBalance - unseen.filter { $0.amount > 0 }.total)
            let has = max(least, min(most, (carry.held[name] ?? 0) + put - pays)), more = pays - before
            // The rest of what the balance comes down by, it paid in earlier months.
            var paid = fund.fundPaid, rest = fund.fundBalance - has - more; paid[key] = (paid[key] ?? 0) + more - refunded
            for entry in unseen.filter({ $0.date < month && $0.amount > 0 }).sorted(by: { $0.date < $1.date }) where rest > 0.005 {
                let part = min(entry.amount, rest); rest -= part; paid[calendar.monthKey(for: entry.date), default: 0] += part
            }
            fund.fundPaid = paid.mapValues { ($0 * 100).rounded() / 100 }; addToFundOrGoal(name, amount: ((has - fund.fundBalance) * 100).rounded() / 100, categories: lines, goals: goals)
        }
        if partly {
            // Gone by the months, they're one from the start of this one: each can pay what the other was short of.
            for fund in [line, other] where short > 0.005 {
                let part = min(short, fund.fundBalance); short -= part
                addToFundOrGoal(fund.name, amount: -part, categories: lines, goals: goals); fund.fundPaid[key] = (((fund.fundPaid[key] ?? 0) + part) * 100).rounded() / 100
            }
        }
        let hasTodays = [line, other].contains { fund in (fund.fundBalanceDate ?? today) > today || purchases(of: fund).contains { $0.date >= today } }
        other.fundBalanceDate = hasTodays ? tomorrow : today
    }
    private static func deleted(_ line: BudgetCategory, movingTo destination: BudgetCategory?, in context: ModelContext) {
        let name = line.name, goals = all(SavingsGoal.self, context), lines = all(BudgetCategory.self, context)
        // A fund and a goal with the same name are one pot; the goal goes on holding it.
        let goalKeepsIt = line.isFund && goals.contains { same($0.name, name) }
        let movesBalance = line.isFund && !goalKeepsIt && destination?.isFund == true
        if movesBalance, let destination { bringUpToDate(line, destination, in: context) }
        // What it planned in earlier months stays part of them, with the entries it had then.
        let past = pastPlans(of: line)
        if line.isFund, !goalKeepsIt {
            for allocation in all(NetAllocation.self, context) where putInFund(allocation, name) {
                if movesBalance, let destination { allocation.target = destination.name } else { context.delete(allocation) }
            }
        }
        let moved = destination == nil ? [:] : entriesByDay(name, in: past, context)
        if let destination {
            if movesBalance {
                destination.fundPaid = destination.fundPaid.merging(line.fundPaid, uniquingKeysWith: +)
                addToFundOrGoal(destination.name, amount: line.fundBalance, categories: lines, goals: goals)
            }
            moveEntries(from: name, to: destination.name, in: context)
        } else {
            for item in all(PauseItem.self, context) where item.category == name { item.category = nil }
        }
        // Net assigned to it in earlier months follows the entries it paid for, or both would count as money used. (Not if those months
        // still have the line.)
        if let destination, !line.isFund, !destination.isFund, past.isEmpty {
            for allocation in all(NetAllocation.self, context) where !isThisMonth(allocation) && paidForALine(allocation) && allocation.target == name {
                if destination.isFlexible { allocation.target = NetAllocator.flexibleName; allocation.kind = AllocationTarget.Kind.flexible.rawValue } else { allocation.target = destination.name }
            }
        }
        // Net assigned to it this month follows its entries if it can, and otherwise is free to assign again.
        var following = 0.0
        for allocation in all(NetAllocation.self, context) where isThisMonth(allocation) && namesLine(allocation) && AllocationKinds.isFromNet(allocation.kind) && allocation.target == name {
            if goalKeepsIt { continue }
            guard let destination else { context.delete(allocation); continue }
            if movesBalance { allocation.target = destination.name }
            else if line.isFund || destination.isFund { context.delete(allocation) }
            else if destination.isFlexible { allocation.target = NetAllocator.flexibleName; allocation.kind = AllocationTarget.Kind.flexible.rawValue; following += allocation.amount }
            else { allocation.target = destination.name; following += allocation.amount; if isTaxLine(destination, context) { allocation.kind = AllocationTarget.Kind.tax.rawValue } }
        }
        if let destination, following > 0 { freeWhatDoesNotFit(following, in: destination, context: context) }
        for settings in all(FinanceSettings.self, context) where same(settings.surplusTarget, name) && !goalKeepsIt {
            settings.surplusTarget = destination?.isFund == true ? destination!.name : ""
        }
        record(.line, from: name, to: destination?.name, removed: true, past: past, moved: moved, in: context)
        context.delete(line)
    }

    /// Keeps the assignments true when a line becomes a different kind of line. Part of an `edit`.
    static func kindChanged(_ line: BudgetCategory, from old: LineKind, in context: ModelContext) {
        guard line.kind != old else { return }
        if old == .everyday { return leftEveryday(line, in: context) }
        let inIt = all(NetAllocation.self, context).filter { putInFund($0, line.name) }.reduce(0) { $0 + $1.amount }
        // What it won't need any more is free to assign again. (A fund has what its balance says; what was assigned to the bill isn't in it.)
        let given = all(NetAllocation.self, context).filter { isThisMonth($0) && namesLine($0) && AllocationKinds.isFromNet($0.kind) && $0.kind != AllocationTarget.Kind.tax.rawValue && $0.target == line.name }
        let needs = max(line.kind == .fund ? 0 : line.monthlyLimit, spentThisMonth([line.name], context, .now))
        if old != .fund || !all(SavingsGoal.self, context).contains(where: { same($0.name, line.name) }) { free(given.reduce(0) { $0 + $1.amount } - needs, from: given, in: context) }
        guard line.kind != .fund else {
            // The rest was spent: put in the fund and paid out again, before its balance was typed.
            let paid = given.filter { !$0.isDeleted }
            for allocation in paid { allocation.kind = AllocationTarget.Kind.fund.rawValue; allocation.byHand = true; allocation.paidOut = true; allocation.date = min(allocation.date, beforeToday) }
            if !paid.isEmpty { line.fundPaid[Calendar.books.monthKey(for: .now), default: 0] += paid.reduce(0) { $0 + $1.amount } }
            return
        }
        let goalKeepsIt = all(SavingsGoal.self, context).contains { same($0.name, line.name) }
        for allocation in all(NetAllocation.self, context) where isThisMonth(allocation) && namesLine(allocation) && AllocationKinds.isFromNet(allocation.kind) && allocation.target == line.name {
            if old == .fund, goalKeepsIt { continue }
            allocation.byHand = false; allocation.paidOut = false
            if line.kind == .everyday { allocation.target = NetAllocator.flexibleName; allocation.kind = AllocationTarget.Kind.flexible.rawValue }
            else { allocation.kind = AllocationTarget.Kind.planned.rawValue }
        }
        // Everyday lines share one pot: it may cover what this one was overspent by.
        if line.kind == .everyday, !(old == .fund && goalKeepsIt) { freeWhatDoesNotFit(given.filter { !$0.isDeleted }.reduce(0) { $0 + $1.amount }, in: line, context: context) }
        guard old == .fund, !goalKeepsIt else { return }
        // (`edit` works the balance out itself, unless the budget was only started this month.)
        for allocation in all(NetAllocation.self, context) where putInFund(allocation, line.name) { context.delete(allocation) }
        line.fundBalance = max(0, ((line.fundBalance - inIt) * 100).rounded() / 100)
    }

    /// A balance typed today has what was put in today in it. This was put in, and spent, before.
    private static var beforeToday: Date { Calendar.books.startOfDay(for: .now).addingTimeInterval(-1) }
    /// Net that was assigned is free to assign again, but for what a fund or goal has already spent: its balance hasn't got that to give back.
    /// - Returns: what stays assigned, by fund.
    @discardableResult static func undo(_ batch: [NetAllocation], in context: ModelContext) -> [String: Double] {
        let lines = all(BudgetCategory.self, context), goals = all(SavingsGoal.self, context)
        var spent: [String: Double] = [:]
        for allocation in batch where !allocation.isDeleted {
            if [AllocationTarget.Kind.fund.rawValue, AllocationTarget.Kind.extra.rawValue].contains(allocation.kind) {
                if allocation.paidOut { takenBack(allocation, in: context) } else {
                    // It leaves the balance the same way whether the app or the person put it there, so it can't be given back twice.
                    let name = allocation.target, has = lines.first { $0.isFund && same($0.name, name) }?.fundBalance ?? goals.first { same($0.name, name) }?.saved ?? allocation.amount
                    let back = (min(allocation.amount, max(0, has)) * 100).rounded() / 100, rest = ((allocation.amount - back) * 100).rounded() / 100
                    addToFundOrGoal(name, amount: -back, categories: lines, goals: goals)
                    if rest > 0.005 { allocation.amount = rest; spent[name, default: 0] += rest; continue }
                }
            }
            context.delete(allocation)
        }
        return spent
    }
    /// Net that a fund was given and had paid out again before its balance was typed: the fund didn't pay with it after all.
    static func takenBack(_ allocation: NetAllocation, in context: ModelContext) {
        guard allocation.paidOut, let fund = all(BudgetCategory.self, context).first(where: { $0.isFund && same($0.name, allocation.target) }), let paid = fund.fundPaid[allocation.monthKey], paid > 0 else { return }
        fund.fundPaid[allocation.monthKey] = ((paid - min(paid, allocation.amount)) * 100).rounded() / 100
    }
    /// The Net the everyday lines share that this one spent, and what the rest has no use for if it needs more, goes with it.
    private static func leftEveryday(_ line: BudgetCategory, in context: ModelContext) {
        let shared = all(NetAllocation.self, context).filter { isThisMonth($0) && $0.kind == AllocationTarget.Kind.flexible.rawValue }.sorted { $0.date > $1.date }
        let others = all(BudgetCategory.self, context).filter { $0.isFlexible && $0.id != line.id }, theirs = spentThisMonth(others.map(\.name), context, .now), spent = spentThisMonth([line.name], context, .now)
        let here = shared.reduce(0) { $0 + $1.amount }, paid = min(spent, max(0, here - theirs))
        let more = line.kind == .fund ? 0 : min(max(0, line.monthlyLimit - spent), max(0, here - paid - max(theirs, others.reduce(0) { $0 + $1.monthlyLimit })))
        var left = ((paid + more) * 100).rounded() / 100; let moved = left
        for allocation in shared where left > 0.005 {
            let part = min(left, allocation.amount); left -= part
            let own = allocation.moved(to: line.name, kind: line.kind == .fund ? .fund : .planned, amount: part)
            if line.kind == .fund { own.date = min(allocation.date, beforeToday) }
            own.byHand = line.kind == .fund; own.paidOut = own.byHand; context.insert(own)
            free(part, from: [allocation], in: context)
        }
        // Put in the fund and paid out again, before its balance was typed.
        if line.kind == .fund, moved > 0.005 { line.fundPaid[Calendar.books.monthKey(for: .now), default: 0] += moved }
    }
    /// Another line is the tax reserve's. What was assigned for taxes this month still is, and so is what the new line was given.
    static func chooseTaxLine(_ name: String, settings: FinanceSettings, in context: ModelContext) {
        edit(in: context) {
            defer { settings.taxLineName = name }
            guard !same(name, settings.taxLineName) else { return }
            let lines = all(BudgetCategory.self, context), tax = AllocationTarget.Kind.tax.rawValue, mine = all(NetAllocation.self, context).filter(isThisMonth), given = mine.filter { $0.kind == tax }
            // What the old line's own purchases used of it stays with that line, as far as the reserve has it. The rest is still for taxes.
            if let old = lines.first(where: { same($0.name, settings.taxLineName) }), !old.isFund {
                let reserve = TaxReserve.balance(adjustment: settings.taxReserveAdjustment, allocations: all(NetAllocation.self, context), payments: all(EstimatedTaxPayment.self, context))
                var used = (min(spentThisMonth([old.name], context, .now), given.reduce(0) { $0 + $1.amount }, max(0, reserve)) * 100).rounded() / 100
                for allocation in given.sorted(by: { $0.date < $1.date }) where used > 0.005 {
                    let part = (min(used, allocation.amount) * 100).rounded() / 100; used -= part
                    context.insert(allocation.moved(to: old.isFlexible ? NetAllocator.flexibleName : old.name, kind: old.isFlexible ? .flexible : .planned, amount: part))
                    free(part, from: [allocation], in: context)
                }
            }
            let new = lines.first { same($0.name, name) }?.name ?? name
            for allocation in given where !allocation.isDeleted { allocation.target = new }
            for allocation in mine where paidForALine(allocation) && same(allocation.target, name) { allocation.kind = tax }
        }
    }

    static func apply(_ numbers: [UUID: Int], to lines: [BudgetCategory]) {
        for line in lines { if let number = numbers[line.id], line.sortOrder != number { line.sortOrder = number } }
    }

    // MARK: Goals

    static func rename(_ goal: SavingsGoal, to name: String, in context: ModelContext) {
        let old = goal.name, new = BudgetNames.clean(name)
        guard !new.isEmpty, new != old else { return }
        let lines = all(BudgetCategory.self, context)
        if let fund = lines.first(where: { $0.isFund && same($0.name, old) }) { rename(fund, to: new, in: context) }
        else if !lines.contains(where: { $0.name == old }) {
            for allocation in all(NetAllocation.self, context) where namesLine(allocation) && allocation.target == old { allocation.target = new }
            for settings in all(FinanceSettings.self, context) where same(settings.surplusTarget, old) { settings.surplusTarget = new }
        }
        if goal.name != new { record(.goal, from: old, to: new, removed: false, in: context); goal.name = new; goal.addedByHand = true }
    }

    static func delete(_ goal: SavingsGoal, in context: ModelContext) {
        let name = goal.name
        if !all(BudgetCategory.self, context).contains(where: { $0.isFund && same($0.name, name) }) {
            for allocation in all(NetAllocation.self, context) where isThisMonth(allocation) && [AllocationTarget.Kind.extra.rawValue, AllocationTarget.Kind.fund.rawValue].contains(allocation.kind) && allocation.target == name { context.delete(allocation) }
            for settings in all(FinanceSettings.self, context) where same(settings.surplusTarget, name) { settings.surplusTarget = "" }
        }
        record(.goal, from: name, to: nil, removed: true, in: context)
        context.delete(goal)
    }

    /// Notes that a fund's balance was typed, so purchases it already reflects aren't taken off again (`NetCarry`). A lower balance, or a
    /// new fund's, is what's in it now. A higher one may only add to the old figure, so purchases still to be taken off stay that way.
    /// - Parameter held: the balance before; nil for a line that wasn't a fund.
    /// - Parameter moved: how much of the rise was recorded as Net put in it (`recordMoved`).
    static func balanceTyped(_ fund: BudgetCategory, was held: Double?, moved: Double = 0, in context: ModelContext, now: Date = .now) {
        let calendar = Calendar.books, month = calendar.startOfMonth(for: now), entries = fundEntries(fund, in: context)
        let unseen = entries.filter { entry in entry.date < calendar.endOfDay(for: now) && fund.fundBalanceDate.map { entry.date >= $0 } ?? true }
        var old = held.map { $0 + moved }, pays = 0.0
        if let held, held < 0.005, moved > 0.005, unseen.total > 0.005 {
            // It paid for what was bought this month with what the records and the plan had put in it (the balance didn't show that). If
            // that wasn't enough, the rest was paid with something else: what's moved in now is only what it has from here on.
            let had = hadBefore(moved, in: fund, showing: held, in: context, now: now)
            if had.all < 0.005 || (had.all < unseen.total - 0.005 && unseen.allSatisfy { $0.date >= month }) { old = held; pays = had.recorded }
        }
        guard var typed = FundBalance.typed(fund.fundBalance, was: old, entries: entries, paid: fund.fundPaid, asOf: fund.fundBalanceDate, now: now) else { return }
        if pays > 0.005 { typed.paid[calendar.monthKey(for: now), default: 0] += (pays * 100).rounded() / 100 }
        fund.fundPaid = typed.paid; fund.fundBalanceDate = typed.asOf
    }
    /// What a fund whose balance shows nothing had before `moved` was put in it: recorded (from earlier months, and Net assigned to it),
    /// and in all, with what this month's plan has for it.
    private static func hadBefore(_ moved: Double, in fund: BudgetCategory, showing held: Double, in context: ModelContext, now: Date) -> (recorded: Double, all: Double) {
        let balance = fund.fundBalance; fund.fundBalance = held; defer { fund.fundBalance = balance }
        let key = Calendar.books.monthKey(for: now), put = all(NetAllocation.self, context).filter { $0.monthKey == key && $0.target == fund.name }
        func given(_ kind: AllocationTarget.Kind) -> Double { put.filter { $0.kind == kind.rawValue }.reduce(0) { $0 + $1.amount } }
        // (What's moved in counts toward the plan first.)
        let planned = given(.fund), extra = given(.extra), before = max(0, planned + extra - moved), extraBefore = max(0, extra - max(0, moved - planned))
        // (Less what the balance came down for this month: that's gone.)
        let recorded = max(0, (NetAssignment.carry(in: context, now: now).canPay[fund.name] ?? 0) + before - max(0, fund.fundPaid[key] ?? 0))
        return (recorded, recorded + max(0, max(planned, fund.monthlyLimit) + extraBefore - before))
    }
    /// A fund's purchases and refunds, with those of the funds that were put in it: its balance has theirs.
    private static func fundEntries(_ fund: BudgetCategory, in context: ModelContext) -> [LedgerEntry] {
        let gone = all(LineChange.self, context).deletedLines().filter { $0.entriesNow.map { same($0, fund.name) } ?? false }.map(\.line)
        return plannedEntries(context).matchingRefunds().filter { entry in
            guard entry.isPersonalExpense else { return false }
            return entry.category == fund.name || gone.contains { $0.name == entry.category && $0.planned(in: Calendar.books.monthKey(for: entry.date)).isFund }
        }
    }
    /// Money put in a fund or goal by hand that came out of this month's Net: recorded the way Assign Net does, so it isn't also
    /// counted as here. First what the fund's plan still wants this month, then extra.
    /// - Parameter left: what was left to assign before the balance changed.
    /// - Returns: what was recorded. A balance typed then is higher by that for no other reason.
    @discardableResult static func recordMoved(_ amount: Double, to name: String, left: Double, in context: ModelContext, now: Date = .now) -> Double {
        let amount = (min(amount, left) * 100).rounded() / 100
        guard amount > 0.005 else { return 0 }
        let month = Calendar.books.startOfMonth(for: now), key = Calendar.books.monthKey(for: now), batch = UUID()
        let fund = all(BudgetCategory.self, context).first { $0.isFund && same($0.name, name) }, target = fund?.name ?? name
        let given = all(NetAllocation.self, context).filter { $0.monthKey == key && $0.kind == AllocationTarget.Kind.fund.rawValue && $0.target == target }.reduce(0) { $0 + $1.amount }
        let planned = (min(amount, max(0, (fund?.monthlyLimit ?? 0) - given)) * 100).rounded() / 100, extra = ((amount - planned) * 100).rounded() / 100
        for (kind, value) in [(AllocationTarget.Kind.fund, planned), (.extra, extra)] where value > 0.005 {
            let allocation = NetAllocation(batchID: batch, date: now, monthStart: month, target: target, kind: kind.rawValue, amount: value)
            allocation.byHand = true; context.insert(allocation)
        }
        return amount
    }

    // MARK: iCloud

    /// Drops other devices' copies of lines and goals, then points entries made under an old name at the line's new one.
    /// True when anything changed (the caller saves).
    static func tidy(lines: [BudgetCategory], goals: [SavingsGoal], transactions: [Transaction], changes: [LineChange], in context: ModelContext) -> Bool {
        var changed = false
        let history = changes.history(), goalHistory = changes.history(.goal)
        let extraLines = BudgetDuplicates.toDelete(lines.map { .init(id: $0.id, name: $0.name, createdAt: $0.createdAt, addedByHand: $0.addedByHand) }, history: history, starterNames: StarterBudget.lineNames)
        let extraGoals = BudgetDuplicates.toDelete(goals.map { .init(id: $0.id, name: $0.name, createdAt: $0.createdAt, addedByHand: $0.addedByHand) }, history: goalHistory, starterNames: [StarterBudget.goalName])
        for line in lines where extraLines.contains(line.id) { context.delete(line); changed = true }
        for goal in goals where extraGoals.contains(goal.id) { context.delete(goal); changed = true }
        let live = Set(lines.filter { !extraLines.contains($0.id) }.map(\.name))
        guard !live.isEmpty else { return changed }
        // A rename that changed only capitals leaves no record, so another device's entries are matched by the letters.
        let spelled = Dictionary(live.map { ($0.lowercased(), $0) }, uniquingKeysWith: min)
        func correction(_ name: String, renamesOnly: Bool = false) -> String? {
            live.contains(name) ? nil : spelled[name.lowercased()] ?? history.correction(for: name, live: live, renamesOnly: renamesOnly)
        }
        for tx in transactions where !tx.isDeleted && !tx.isIncome && tx.ledgerScope == "personal" {
            if let now = correction(tx.category) { tx.category = now; changed = true }
            for name in PurchaseSplit.categories(tx.splitsJSON, scope: "personal") {
                if let now = correction(name) { tx.splitsJSON = PurchaseSplit.renaming(tx.splitsJSON, from: name, to: now); changed = true }
            }
        }
        for rule in all(MerchantRule.self, context) where rule.scope == "personal" {
            if let now = correction(rule.category) { rule.category = now; changed = true }
        }
        for item in all(PauseItem.self, context) {
            if let name = item.category, let now = correction(name) { item.category = now; changed = true }
        }
        // Renames only: where a deleted line's assignments belong was settled when it was deleted.
        func renamed(_ name: String) -> String? { correction(name, renamesOnly: true) }
        for allocation in all(NetAllocation.self, context) where namesLine(allocation) {
            if let now = renamed(allocation.target) { allocation.target = now; changed = true }
        }
        // What was put in a fund that both devices moved into another, and one of them moved on from there (or that one renamed, and the
        // other moved into another): the older name may have won.
        let funds = Set(lines.filter { !$0.isDeleted && $0.isFund }.map(\.name))
        for allocation in all(NetAllocation.self, context) where !live.contains(allocation.target) && putInFund(allocation, allocation.target) && !goals.contains(where: { same($0.name, allocation.target) }) {
            if let gone = history.change(of: allocation.target), !gone.removed || allocation.date > gone.at { continue }
            guard let now = history.potNow(for: allocation.target, live: live), funds.contains(now) else { continue }
            allocation.target = now; changed = true
        }
        for settings in all(FinanceSettings.self, context) {
            if let now = renamed(settings.taxLineName) { settings.taxLineName = now; changed = true }
            if !settings.surplusTarget.isEmpty, let now = renamed(settings.surplusTarget) { settings.surplusTarget = now; changed = true }
        }
        if freeWhatBothMoved(changes, in: context) { changed = true }
        return changed
    }
    /// Two devices edited the plan, neither knowing of the other's edit, and each moved or freed part of the same Net: of each assignment one
    /// device's amount won, and what both put with a line is there twice. What no line needs is free to assign again.
    private static func freeWhatBothMoved(_ changes: [LineChange], in context: ModelContext, now: Date = .now) -> Bool {
        let key = Calendar.books.monthKey(for: now), edits = changes.filter { !$0.isDeleted && $0.kind == LineChangeInfo.Kind.month.rawValue && $0.fromName == key }
        guard edits.count > 1, let last = edits.map(\.changedAt).max() else { return false }
        let points = edits.compactMap(\.checkpoint), apart = points.indices.filter { a in !points.indices.contains { b in b != a && points[b].knows(points[a]) && (b < a || !points[a].knows(points[b])) } }.map { points[$0] }
        // A line or an amount that isn't here yet would look like one that needs nothing. A purchase that isn't was known to the edit.
        guard apart.count > 1, NetCarry.Checkpoint.haveArrived(apart, plan: thisMonthsPlan(context)) else { return false }
        func known(_ line: BudgetCategory) -> Double { apart.compactMap { $0.spent[line.id.uuidString] }.max() ?? 0 }
        let lines = all(BudgetCategory.self, context), needed = needs(context, now), names = Set(lines.map(\.name))
        var mine = all(NetAllocation.self, context).filter { isThisMonth($0) && !$0.isDeleted && $0.date <= last }, changed = false
        // Both made the same edit, and each moved the same Net. (Every device keeps the same one.)
        for same in Dictionary(grouping: mine.filter(\.isWhereItMoved), by: \.movedFrom).values where same.count > 1 {
            for extra in same.sorted(by: { ($1.amount, $0.id.uuidString) < ($0.amount, $1.id.uuidString) }).dropFirst() { context.delete(extra); changed = true }
        }
        mine.removeAll(where: \.isDeleted)
        func fit(_ allocations: [NetAllocation], to need: Double) {
            let more = allocations.reduce(0) { $0 + $1.amount } - need
            if more > 0.005 { free(more, from: allocations, in: context); changed = true }
        }
        fit(mine.filter { $0.kind == AllocationTarget.Kind.flexible.rawValue }, to: max(needed.everyday, lines.filter(\.isFlexible).reduce(0) { $0 + known($1) }))
        for line in lines {
            if let need = needed.bills[line.id] { fit(mine.filter { paidForALine($0) && $0.target == line.name }, to: max(need, known(line))) }
            else if line.isFund { fit(mine.filter { $0.paidOut && $0.target == line.name }, to: max(spentThisMonth([line.name], context, now), known(line))) }
        }
        fit(mine.filter { paidForALine($0) && !names.contains($0.target) }, to: 0)
        return changed
    }
}
