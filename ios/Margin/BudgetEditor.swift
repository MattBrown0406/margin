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

    static func usesLine(_ tx: Transaction, _ name: String) -> Bool {
        !tx.isIncome && tx.ledgerScope == "personal" && (tx.category == name || PurchaseSplit.categories(tx.splitsJSON, scope: "personal").contains(name))
    }
    private static func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
    /// Assignments whose `target` is a line or goal name (not the everyday pot, and not a job).
    private static func namesLine(_ allocation: NetAllocation) -> Bool {
        allocation.kind != AllocationTarget.Kind.flexible.rawValue && !JobTaxSetAside.isDecision(allocation)
    }
    private static func isThisMonth(_ allocation: NetAllocation) -> Bool { allocation.monthKey == Calendar.current.monthKey(for: .now) }

    /// A name is in use again: what used to be known about it no longer applies.
    static func forget(_ kind: LineChangeInfo.Kind, _ name: String, in context: ModelContext) {
        for change in all(LineChange.self, context) where change.kind == kind.rawValue && same(change.fromName, name) { context.delete(change) }
    }
    /// A new line takes over whatever is still saved under its name, however that was capitalized.
    static func takeName(_ name: String, in context: ModelContext) {
        forget(.line, name, in: context)
        let used = Set(all(Transaction.self, context).filter { !$0.isIncome && $0.ledgerScope == "personal" }.flatMap { $0.splitParts.map(\.category) } + all(MerchantRule.self, context).filter { $0.scope == "personal" }.map(\.category))
        for other in used where same(other, name) && other != name { moveEntries(from: other, to: name, in: context) }
    }
    private static func record(_ kind: LineChangeInfo.Kind, from old: String, to new: String?, removed: Bool, in context: ModelContext) {
        if let new, !removed { forget(kind, new, in: context) }
        if let new, same(old, new) { return }     // only the capitals changed
        forget(kind, old, in: context)
        context.insert(LineChange(kind: kind, from: old, to: new, removed: removed))
    }

    // MARK: Lines

    static func rename(_ line: BudgetCategory, to name: String, in context: ModelContext) {
        let old = line.name, new = BudgetNames.clean(name)
        guard !new.isEmpty, new != old else { return }
        if line.isFund, let goal = all(SavingsGoal.self, context).first(where: { same($0.name, old) }) {
            // One pot of money under one name.
            record(.goal, from: goal.name, to: new, removed: false, in: context); goal.name = new
        }
        line.name = new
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
        let name = line.name, goals = all(SavingsGoal.self, context), lines = all(BudgetCategory.self, context)
        // A fund and a goal with the same name are one pot; the goal goes on holding it.
        let goalKeepsIt = line.isFund && goals.contains { same($0.name, name) }
        let movesBalance = line.isFund && !goalKeepsIt && destination?.isFund == true
        if let destination {
            if movesBalance {
                destination.fundPaid = destination.fundPaid.merging(line.fundPaid, uniquingKeysWith: +)
                // Its purchases come along, and are taken off (or not) by when the destination's balance was typed.
                func isReflected(_ entry: LedgerEntry, in fund: BudgetCategory) -> Bool { fund.fundBalanceDate.map { entry.date < $0 } ?? false }
                let purchases = all(Transaction.self, context).ledgerEntries.filter { $0.isPersonalExpense && $0.category == name && isReflected($0, in: line) != isReflected($0, in: destination) }
                addToFundOrGoal(destination.name, amount: max(0, line.fundBalance + purchases.reduce(0) { $0 + (isReflected($1, in: line) ? $1.amount : -$1.amount) }), categories: lines, goals: goals)
            }
            moveEntries(from: name, to: destination.name, in: context)
        } else {
            for item in all(PauseItem.self, context) where item.category == name { item.category = nil }
        }
        // Net assigned to it in earlier months follows the entries it paid for, or both would count as money used.
        if let destination, !line.isFund, !destination.isFund {
            for allocation in all(NetAllocation.self, context) where !isThisMonth(allocation) && [AllocationTarget.Kind.bill.rawValue, AllocationTarget.Kind.planned.rawValue].contains(allocation.kind) && allocation.target == name {
                if destination.isFlexible { allocation.target = NetAllocator.flexibleName; allocation.kind = AllocationTarget.Kind.flexible.rawValue } else { allocation.target = destination.name }
            }
        }
        // Net assigned to it this month follows its entries if it can, and otherwise is free to assign again.
        for allocation in all(NetAllocation.self, context) where isThisMonth(allocation) && namesLine(allocation) && AllocationKinds.isFromNet(allocation.kind) && allocation.target == name {
            if goalKeepsIt { continue }
            guard let destination else { context.delete(allocation); continue }
            if movesBalance { allocation.target = destination.name }
            else if line.isFund || destination.isFund { context.delete(allocation) }
            else if destination.isFlexible { allocation.target = NetAllocator.flexibleName; allocation.kind = AllocationTarget.Kind.flexible.rawValue }
            else { allocation.target = destination.name }
        }
        for settings in all(FinanceSettings.self, context) where same(settings.surplusTarget, name) && !goalKeepsIt {
            settings.surplusTarget = destination?.isFund == true ? destination!.name : ""
        }
        record(.line, from: name, to: destination?.name, removed: true, in: context)
        context.delete(line)
    }

    /// Keeps this month's assignments true when a line becomes a different kind of line.
    static func kindChanged(_ line: BudgetCategory, from old: LineKind, in context: ModelContext) {
        guard line.kind != old, old != .everyday, line.kind != .fund else { return }
        let goalKeepsIt = all(SavingsGoal.self, context).contains { same($0.name, line.name) }
        for allocation in all(NetAllocation.self, context) where isThisMonth(allocation) && namesLine(allocation) && AllocationKinds.isFromNet(allocation.kind) && allocation.target == line.name {
            if old == .fund, goalKeepsIt { continue }
            if line.kind == .everyday { allocation.target = NetAllocator.flexibleName; allocation.kind = AllocationTarget.Kind.flexible.rawValue }
            else { allocation.kind = AllocationTarget.Kind.planned.rawValue }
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
        if goal.name != new { record(.goal, from: old, to: new, removed: false, in: context); goal.name = new }
    }

    static func delete(_ goal: SavingsGoal, in context: ModelContext) {
        let name = goal.name
        if !all(BudgetCategory.self, context).contains(where: { $0.isFund && same($0.name, name) }) {
            for allocation in all(NetAllocation.self, context) where isThisMonth(allocation) && allocation.kind == AllocationTarget.Kind.extra.rawValue && allocation.target == name { context.delete(allocation) }
            for settings in all(FinanceSettings.self, context) where same(settings.surplusTarget, name) { settings.surplusTarget = "" }
        }
        record(.goal, from: name, to: nil, removed: true, in: context)
        context.delete(goal)
    }

    /// Notes that a fund's balance was typed, so purchases it already reflects aren't taken off again (`NetCarry`). A lower balance, or a
    /// new fund's, is what's in it now. A higher one may only add to the old figure, so purchases still to be taken off stay that way.
    /// - Parameter old: the balance before; nil for a line that wasn't a fund.
    static func balanceTyped(_ fund: BudgetCategory, was old: Double?, in context: ModelContext, now: Date = .now) {
        if let old, abs(fund.fundBalance - old) < 0.005 { return }
        let today = Calendar.current.startOfDay(for: now), tomorrow = Calendar.current.endOfDay(for: now)
        let purchases = all(Transaction.self, context).ledgerEntries.filter { $0.isPersonalExpense && $0.category == fund.name && $0.date < tomorrow }
        let new = purchases.filter { entry in fund.fundBalanceDate.map { entry.date >= $0 } ?? true }
        var unexplained = 0.0
        if let old {
            // The fund paid for them as far as its balance came down. (A refund brings back what it paid.) Today's count again: the
            // balance may have been typed between two of them.
            var paid = fund.fundPaid, change = old - fund.fundBalance
            let recent = purchases.filter { entry in (entry.date >= today || fund.fundBalanceDate.map { entry.date >= $0 } ?? true) && entry.amount * change > 0 }
            for (month, amount) in Dictionary(recent.map { (Calendar.current.monthKey(for: $0.date), $0.amount) }, uniquingKeysWith: +).sorted(by: { $0.key > $1.key }) {
                let part = amount > 0 ? min(max(0, change), amount) : max(min(0, change), amount)
                paid[month, default: 0] += part; change -= part
            }
            // Lowered with no purchase recorded for it yet: most likely it's on its way (from the bank, or typed next).
            if change > 0.005 { unexplained = change; paid[Calendar.current.monthKey(for: now), default: 0] += change }
            fund.fundPaid = paid.mapValues { ($0 * 100).rounded() / 100 }
        }
        if let old, fund.fundBalance > old, min(old, new.total) > 0.005 { return }      // an empty fund paid for none of them
        // One recorded today is reflected, and so is one the balance came down for; any other still to be recorded today isn't.
        fund.fundBalanceDate = unexplained > 0 || purchases.contains { $0.date >= today } ? tomorrow : today
    }
    /// Money put in a fund or goal by hand that came out of this month's Net: recorded the way Assign Net does, so it isn't also
    /// counted as here. First what the fund's plan still wants this month, then extra.
    /// - Parameter left: what was left to assign before the balance changed.
    static func recordMoved(_ amount: Double, to name: String, left: Double, in context: ModelContext, now: Date = .now) {
        let amount = (min(amount, left) * 100).rounded() / 100
        guard amount > 0.005 else { return }
        let month = Calendar.current.startOfMonth(for: now), key = Calendar.current.monthKey(for: now), batch = UUID()
        let fund = all(BudgetCategory.self, context).first { $0.isFund && same($0.name, name) }, target = fund?.name ?? name
        let given = all(NetAllocation.self, context).filter { $0.monthKey == key && $0.kind == AllocationTarget.Kind.fund.rawValue && $0.target == target }.reduce(0) { $0 + $1.amount }
        let planned = (min(amount, max(0, (fund?.monthlyLimit ?? 0) - given)) * 100).rounded() / 100, extra = ((amount - planned) * 100).rounded() / 100
        for (kind, value) in [(AllocationTarget.Kind.fund, planned), (.extra, extra)] where value > 0.005 {
            let allocation = NetAllocation(batchID: batch, date: now, monthStart: month, target: target, kind: kind.rawValue, amount: value)
            allocation.byHand = true; context.insert(allocation)
        }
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
        guard !history.isEmpty else { return changed }

        let live = Set(lines.filter { !extraLines.contains($0.id) }.map(\.name))
        guard !live.isEmpty else { return changed }
        for tx in transactions where !tx.isDeleted && !tx.isIncome && tx.ledgerScope == "personal" {
            if let now = history.correction(for: tx.category, live: live) { tx.category = now; changed = true }
            for name in PurchaseSplit.categories(tx.splitsJSON, scope: "personal") {
                if let now = history.correction(for: name, live: live) { tx.splitsJSON = PurchaseSplit.renaming(tx.splitsJSON, from: name, to: now); changed = true }
            }
        }
        for rule in all(MerchantRule.self, context) where rule.scope == "personal" {
            if let now = history.correction(for: rule.category, live: live) { rule.category = now; changed = true }
        }
        for item in all(PauseItem.self, context) {
            if let name = item.category, let now = history.correction(for: name, live: live) { item.category = now; changed = true }
        }
        // Renames only: where a deleted line's assignments belong was settled when it was deleted.
        func renamed(_ name: String) -> String? { history.correction(for: name, live: live, renamesOnly: true) }
        for allocation in all(NetAllocation.self, context) where namesLine(allocation) {
            if let now = renamed(allocation.target) { allocation.target = now; changed = true }
        }
        for settings in all(FinanceSettings.self, context) {
            if let now = renamed(settings.taxLineName) { settings.taxLineName = now; changed = true }
            if !settings.surplusTarget.isEmpty, let now = renamed(settings.surplusTarget) { settings.surplusTarget = now; changed = true }
        }
        return changed
    }
}
