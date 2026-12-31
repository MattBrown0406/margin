import Foundation
import SwiftData
import Testing
@testable import Margin

/// iCloud brings a budget to another device in pieces, in any order. Whatever that device shows meanwhile, it ends up with the same money, and
/// so does the first one.
@MainActor @Suite struct PartialSyncTests {
    @MainActor private final class Device {
        let container: ModelContainer
        var context: ModelContext { container.mainContext }
        /// The checkpoints and changes it has heard of.
        var known = Set<UUID>()
        init() throws { container = try ModelContainer(for: MarginStore.schema, configurations: [ModelConfiguration(UUID().uuidString, schema: MarginStore.schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]) }
        func all<T: PersistentModel>(_ type: T.Type) throws -> [T] { try context.fetch(FetchDescriptor<T>()) }
        func line(_ name: String) throws -> BudgetCategory? { try all(BudgetCategory.self).first { $0.name == name } }
        func carried() throws -> NetCarry.Carry {
            try context.save()
            return NetAssignment.carry(entries: try all(Transaction.self).ledgerEntries, categories: try all(BudgetCategory.self), allocations: try all(NetAllocation.self), taxPayments: [], settings: nil)
        }
        /// As `RootView` does whenever something arrives.
        @discardableResult func tidy() throws -> Bool {
            let changed = BudgetEditor.tidy(lines: try all(BudgetCategory.self), goals: [], transactions: try all(Transaction.self), changes: try all(LineChange.self), in: context)
            try context.save(); return changed
        }
        func setLimit(_ limit: Double, of name: String) throws {
            guard let line = try line(name) else { return }
            BudgetEditor.edit(in: context) { BudgetEditor.keepPast(of: line); line.monthlyLimit = limit }; try context.save()
        }

        func pullLines(_ other: Device, _ wanted: (String) -> Bool = { _ in true }) throws {
            let theirs = try other.all(BudgetCategory.self)
            for line in theirs where wanted(line.name) {
                let mine = try all(BudgetCategory.self).first { $0.id == line.id } ?? { let new = BudgetCategory(name: "", icon: "circle", monthlyLimit: 0, colorHex: "0"); new.id = line.id; context.insert(new); return new }()
                mine.name = line.name; mine.monthlyLimit = line.monthlyLimit; mine.isFlexible = line.isFlexible; mine.isFund = line.isFund; mine.dueDay = line.dueDay
                mine.fundBalance = line.fundBalance; mine.fundBalanceDate = line.fundBalanceDate; mine.fundPaidJSON = line.fundPaidJSON
                mine.createdAt = line.createdAt; mine.pastPlansJSON = line.pastPlansJSON; mine.addedByHand = line.addedByHand; mine.sortOrder = line.sortOrder
            }
        }
        func pullEntries(_ other: Device, _ wanted: (Date) -> Bool = { _ in true }) throws {
            let have = Set(try all(Transaction.self).map(\.id)), given = Set(try all(NetAllocation.self).map(\.id))
            for tx in try other.all(Transaction.self) where wanted(tx.date) && !have.contains(tx.id) {
                let new = Transaction(title: tx.title, amount: tx.amount, date: tx.date, category: tx.category, isIncome: tx.isIncome, ledgerScope: tx.ledgerScope, incomeKind: tx.incomeKind, jobID: tx.jobID); new.id = tx.id; new.date = tx.date; context.insert(new)
            }
            for item in try other.all(NetAllocation.self) where wanted(item.date) && !given.contains(item.id) {
                let new = NetAllocation(batchID: item.batchID, date: item.date, monthStart: item.monthStart, target: item.target, kind: item.kind, amount: item.amount); new.id = item.id; new.monthKey = item.monthKey; context.insert(new)
            }
        }
        func pullChanges(_ other: Device) throws {
            let theirs = try other.all(LineChange.self), mine = try all(LineChange.self)
            for change in mine where other.known.contains(change.id) && !theirs.contains(where: { $0.id == change.id }) { context.delete(change) }
            for change in theirs where !known.contains(change.id) {
                let new = LineChange(kind: .init(rawValue: change.kind) ?? .line, from: change.fromName, to: change.toName, removed: change.removed)
                new.id = change.id; new.changedAt = change.changedAt; new.pastPlansJSON = change.pastPlansJSON; new.movedEntriesJSON = change.movedEntriesJSON; new.checkpointJSON = change.checkpointJSON; context.insert(new)
            }
            known.formUnion(theirs.map(\.id)); known.formUnion(mine.map(\.id)); other.known.formUnion(theirs.map(\.id))
        }
        func month(_ offset: Int) -> Date { Calendar.books.date(byAdding: .month, value: offset, to: Calendar.books.startOfMonth(for: .now))! }
        /// Half a year in use: $200 a month left over, and $200 a month in a fund.
        func setUp() throws {
            for (index, (name, limit, kind)) in [("Rent", 2000.0, LineKind.fixed), ("Food", 1000, .everyday), ("Car", 200, .fund), ("Gym", 100, .fixed)].enumerated() {
                let line = BudgetCategory(name: name, icon: "circle", monthlyLimit: limit, colorHex: "0", isFlexible: kind == .everyday, isFund: kind == .fund, fundBalance: kind == .fund ? 1200 : 0)
                line.createdAt = month(-9).addingTimeInterval(Double(index)); context.insert(line)
            }
            for back in 1...6 {
                context.insert(Transaction(title: "Pay", amount: 3500, date: month(-back).addingTimeInterval(86_400), category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net"))
                for (name, amount) in [("Rent", 2000.0), ("Food", 1000), ("Gym", 100)] { context.insert(Transaction(title: "Shop", amount: amount, date: month(-back).addingTimeInterval(5 * 86_400), category: name, ledgerScope: "personal")) }
                context.insert(NetAllocation(batchID: UUID(), date: month(-back).addingTimeInterval(9 * 86_400), monthStart: month(-back), target: "Car", kind: "fund", amount: 200))
            }
            try context.save()
        }
    }
    enum Edit: String, CaseIterable { case amount, deletedFund, deletedLine, fundNowABill }
    private static let pieces = ["older", "newer", "lines", "late line", "changes"]
    private static func orders(_ items: [String]) -> [[String]] { items.count < 2 ? [items] : items.flatMap { item in orders(items.filter { $0 != item }).map { [item] + $0 } } }

    @Test(arguments: Edit.allCases, [Int?.none, 1, 2, 3]) func anyOrderEndsTheSame(edit: Edit, editedAfter: Int?) throws {
        let first = try Device(); try first.setUp()
        switch edit {
        case .amount: try first.setLimit(900, of: "Food")
        case .deletedFund: BudgetEditor.delete(try #require(try first.line("Car")), movingTo: nil, in: first.context)
        case .deletedLine: BudgetEditor.delete(try #require(try first.line("Gym")), movingTo: try first.line("Food"), in: first.context)
        case .fundNowABill:
            let car = try #require(try first.line("Car")); BudgetEditor.edit(in: first.context) { BudgetEditor.keepPast(of: car); car.isFund = false; BudgetEditor.kindChanged(car, from: .fund, in: first.context) }
        }
        let truth = try first.carried(); #expect(truth.money + truth.held.values.reduce(0, +) == 2400, "\(truth)"); #expect(try !first.tidy())
        var notes: [String] = []
        // A different part of the 120 orders each time.
        let salt = Edit.allCases.firstIndex(of: edit)! * 4 + (editedAfter ?? 0), orders = Self.orders(Self.pieces)
        for (which, late) in ["Car", "Food", "Rent"].enumerated() { for (index, order) in orders.enumerated() where try (index + which * 16 + salt) % 40 == 0 && first.line(late) != nil {
            let a = try Device(); try a.pullLines(first); try a.pullEntries(first); try a.pullChanges(first); try a.context.save()
            let b = try Device(), cut = a.month(-3)
            for (step, piece) in order.enumerated() {
                switch piece {
                case "older": try b.pullEntries(a) { $0 < cut }
                case "newer": try b.pullEntries(a) { $0 >= cut }
                case "lines": try b.pullLines(a) { $0 != late }
                case "late line": try b.pullLines(a) { $0 == late }
                default: try b.pullChanges(a)
                }
                try b.context.save(); try b.tidy(); _ = try b.carried()
                if step + 1 == editedAfter { try b.setLimit(2100, of: "Rent") }
            }
            try b.tidy(); let onB = try b.carried()
            try a.pullLines(b); try a.pullChanges(b); try a.context.save(); try a.tidy(); let onA = try a.carried()
            #expect(try !a.tidy() && !b.tidy())
            for (name, now) in [("B", onB), ("A", onA)] where abs(now.money - truth.money) > 0.005 || now.held.filter({ $0.value != 0 }) != truth.held.filter({ $0.value != 0 }) {
                notes.append("\(late) late, \(order), \(name): \(now.money) \(now.held) not \(truth.money) \(truth.held)")
            }
        } }
        #expect(notes.isEmpty, "\(notes.count): \(notes.prefix(12).joined(separator: "\n"))")
    }
    /// Someone taps the starter budget while their own is still on its way.
    @Test func theStarterBudgetGivesWay() throws {
        let a = try Device(); try a.setUp(); try a.setLimit(900, of: "Food"); let truth = try a.carried()
        for order in Self.orders(["entries", "lines", "changes"]) {
            let b = try Device(); StarterBudget.insert(into: b.context)
            for piece in order {
                switch piece { case "entries": try b.pullEntries(a); case "lines": try b.pullLines(a); default: try b.pullChanges(a) }
                try b.context.save(); try b.tidy()
            }
            let now = try b.carried(); #expect(now.money == truth.money && now.held["Car"] == truth.held["Car"], "\(order): \(now) not \(truth)")
        }
    }
}
