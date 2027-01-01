import Foundation
import SwiftData
import Testing
@testable import Margin

/// Renames, deletions and iCloud clean-up on the app's real records, each in its own in-memory store.
@MainActor @Suite struct BudgetEditorTests {
    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }

    init() throws {
        container = try ModelContainer(for: MarginStore.schema, configurations: [ModelConfiguration(schema: MarginStore.schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
    }

    private func line(_ name: String, _ limit: Double = 100, kind: LineKind = .everyday, balance: Double = 0) -> BudgetCategory {
        let line = BudgetCategory(name: name, icon: "circle", monthlyLimit: limit, colorHex: "000000", isFlexible: kind == .everyday, isFund: kind == .fund, fundBalance: balance)
        context.insert(line); return line
    }
    private func tx(_ amount: Double, _ category: String, split: [(String, Int)] = [], scope: String = "personal") -> Transaction {
        let tx = Transaction(title: "Shop", amount: amount, category: category, ledgerScope: scope)
        tx.splitsJSON = PurchaseSplit.encode(split.map { SplitPart(category: $0.0, cents: $0.1) }, scope: scope)
        context.insert(tx); return tx
    }
    private func assign(_ amount: Double, _ target: String, _ kind: AllocationTarget.Kind, monthsAgo: Int = 0) -> NetAllocation {
        let calendar = Calendar.current, month = calendar.date(byAdding: .month, value: -monthsAgo, to: calendar.startOfMonth(for: .now))!
        let allocation = NetAllocation(batchID: UUID(), date: month, monthStart: month, target: target, kind: kind.rawValue, amount: amount)
        context.insert(allocation); return allocation
    }
    private func all<T: PersistentModel>(_ type: T.Type) throws -> [T] { try context.fetch(FetchDescriptor<T>()) }
    private func tidy() throws -> Bool {
        let changed = BudgetEditor.tidy(lines: try all(BudgetCategory.self), goals: try all(SavingsGoal.self), transactions: try all(Transaction.self), changes: try all(LineChange.self), in: context)
        try context.save(); return changed
    }

    @Test func aRenameReachesEverythingKeyedByName() throws {
        let fund = line("Car repairs", 150, kind: .fund, balance: 400), fuel = line("Fuel")
        let goal = SavingsGoal(name: "Car repairs", target: 1000, saved: 400, targetDate: .now); context.insert(goal)
        let whole = tx(80, "Car repairs"), split = tx(100, "Fuel", split: [("Car repairs", 3000)]), business = tx(50, "Car repairs", scope: "business")
        let rule = MerchantRule(key: "midas", scope: "personal", category: "Car repairs"), businessRule = MerchantRule(key: "midas", scope: "business", category: "Car repairs")
        let pause = PauseItem(title: "Roof rack", amount: 300, category: "Car repairs"), settings = FinanceSettings()
        settings.surplusTarget = "Car repairs"
        [rule, businessRule].forEach(context.insert); context.insert(pause); context.insert(settings)
        let now = assign(50, "Car repairs", .fund), before = assign(50, "Car repairs", .fund, monthsAgo: 2), everyday = assign(50, NetAllocator.flexibleName, .flexible)
        let closed = ClosedMonth(monthKey: "2026-11", closedAt: .now, workbook: Data("Car repairs".utf8)); context.insert(closed)
        let id = fund.id

        BudgetEditor.rename(fund, to: "  Truck   upkeep ", in: context); try context.save()

        #expect(fund.name == "Truck upkeep"); #expect(fund.id == id); #expect(fund.fundBalance == 400)
        #expect(whole.category == "Truck upkeep"); #expect(split.category == "Fuel"); #expect(split.splitParts.map(\.category) == ["Fuel", "Truck upkeep"])
        #expect(split.splitParts.map(\.cents) == [7000, 3000]); #expect(business.category == "Car repairs")
        #expect(rule.category == "Truck upkeep"); #expect(businessRule.category == "Car repairs"); #expect(pause.category == "Truck upkeep")
        #expect(settings.surplusTarget == "Truck upkeep"); #expect(goal.name == "Truck upkeep")
        #expect(now.target == "Truck upkeep"); #expect(before.target == "Truck upkeep"); #expect(everyday.target == NetAllocator.flexibleName)
        #expect(closed.workbook == Data("Car repairs".utf8))     // a saved close is finished
        #expect(fuel.name == "Fuel")
        let spent = try all(Transaction.self).ledgerEntries.personalSpendingThisMonth(through: .now)
        #expect(spent == ["Truck upkeep": 110, "Fuel": 70])
    }

    @Test func theTaxLineSettingFollowsAndTheLineIsProtected() throws {
        let tax = line("Tax reserve", 850, kind: .fixed), other = line("Fuel"), settings = FinanceSettings(); context.insert(settings)
        #expect(BudgetEditor.deletionProblem(tax, lines: [tax, other], taxLineName: settings.taxLineName) != nil)
        BudgetEditor.rename(tax, to: "IRS money", in: context)
        #expect(settings.taxLineName == "IRS money")
        #expect(BudgetEditor.deletionProblem(tax, lines: [tax, other], taxLineName: settings.taxLineName) != nil)
        #expect(BudgetEditor.deletionProblem(other, lines: [tax, other], taxLineName: settings.taxLineName) == nil)
        #expect(BudgetEditor.deletionProblem(other, lines: [other], taxLineName: settings.taxLineName) != nil)     // the only line
    }

    @Test func deletingWithAMoveKeepsEveryTotal() throws {
        let fun = line("Fun"), dining = line("Dining"), entry = tx(40, "Fun"), split = tx(100, "Dining", split: [("Fun", 2500)])
        let rule = MerchantRule(key: "cinema", scope: "personal", category: "Fun"); context.insert(rule)
        BudgetEditor.delete(fun, movingTo: dining, in: context); try context.save()
        #expect(entry.category == "Dining"); #expect(split.splitParts == [SplitPart(category: "Dining", cents: 10000)]); #expect(rule.category == "Dining")
        #expect(try all(Transaction.self).ledgerEntries.personalSpendingThisMonth(through: .now) == ["Dining": 140])
        #expect(try all(BudgetCategory.self).map(\.name) == ["Dining"])
        #expect(try !tidy())
    }
    @Test func earlierAssignmentsFollowTheEntriesTheyPaidFor() throws {
        let gym = line("Gym", 60, kind: .fixed), rent = line("Rent", 900, kind: .fixed), dining = line("Dining")
        let last = assign(60, "Gym", .bill, monthsAgo: 1)
        BudgetEditor.delete(gym, movingTo: rent, in: context); try context.save()
        #expect(last.target == "Rent" && last.kind == "bill")
        let older = assign(900, "Rent", .bill, monthsAgo: 2)
        BudgetEditor.delete(rent, movingTo: dining, in: context); try context.save()
        #expect(older.target == NetAllocator.flexibleName && older.kind == "flexible" && last.target == NetAllocator.flexibleName)
    }
    @Test func deletingWithoutAMoveLeavesEntriesReadable() throws {
        let gym = line("Gym", 60, kind: .fixed); _ = line("Dining")
        let entry = tx(60, "Gym"), this = assign(60, "Gym", .planned), last = assign(60, "Gym", .planned, monthsAgo: 1)
        BudgetEditor.delete(gym, movingTo: nil, in: context); try context.save()
        #expect(entry.category == "Gym")
        let left = try all(NetAllocation.self).map(\.id)
        #expect(!left.contains(this.id) || this.isDeleted); #expect(left == [last.id])     // this month's Net is free to assign again
        #expect(try !tidy()); #expect(entry.category == "Gym")
    }
    @Test func aDeletedFundsBalanceGoesWhereItWasSent() throws {
        let car = line("Car", 100, kind: .fund, balance: 250.25), home = line("Home", 100, kind: .fund, balance: 100), settings = FinanceSettings()
        settings.surplusTarget = "Car"; context.insert(settings)
        let assigned = assign(50, "Car", .fund)
        BudgetEditor.delete(car, movingTo: home, in: context); try context.save()
        #expect(home.fundBalance == 350.25); #expect(assigned.target == "Home"); #expect(settings.surplusTarget == "Home")
        // Undoing that assignment still takes it out of the fund it's now in.
        addToFundOrGoal(assigned.target, amount: -assigned.amount, categories: try all(BudgetCategory.self), goals: [])
        #expect(home.fundBalance == 300.25)
    }
    @Test func aGoalKeepsThePotWhenItsFundIsDeleted() throws {
        let fund = line("Peace Number", 1000, kind: .fund, balance: 900), other = line("Home", 100, kind: .fund)
        let goal = SavingsGoal(name: "Peace Number", target: 25_000, saved: 900, targetDate: .now); context.insert(goal)
        let assigned = assign(100, "Peace Number", .fund)
        BudgetEditor.delete(fund, movingTo: other, in: context); try context.save()
        #expect(goal.saved == 900); #expect(other.fundBalance == 0); #expect(assigned.target == "Peace Number")
    }
    @Test func assignmentsFollowALineThatChangesKind() throws {
        let rent = line("Gym", 60, kind: .fixed), assigned = assign(60, "Gym", .bill)
        rent.isFlexible = true
        BudgetEditor.kindChanged(rent, from: .fixed, in: context)
        #expect(assigned.target == NetAllocator.flexibleName); #expect(assigned.kind == "flexible")
    }

    @Test func aRenamedOrDeletedStarterLineStaysThatWayOnASecondDevice() throws {
        StarterBudget.insert(into: context)
        let lines = try all(BudgetCategory.self), personal = try #require(lines.first { $0.name == "Personal" }), fun = try #require(lines.first { $0.name == "Fun money" })
        BudgetEditor.rename(personal, to: "Me", in: context); BudgetEditor.delete(fun, movingTo: personal, in: context); try context.save()
        // The second device started with its own starter budget, and spent under the old names, before iCloud caught up.
        for name in ["Personal", "Fun money", "Groceries"] {
            let copy = BudgetCategory(name: name, icon: "circle", monthlyLimit: 300, colorHex: "000000"); copy.createdAt = .distantPast; context.insert(copy)
        }
        let late = tx(12, "Fun money"), lateSplit = tx(30, "Groceries", split: [("Personal", 1000)])
        try context.save()
        #expect(try tidy())
        let names = try all(BudgetCategory.self).map(\.name)
        #expect(names.filter { $0 == "Me" }.count == 1); #expect(!names.contains("Personal")); #expect(!names.contains("Fun money")); #expect(names.filter { $0 == "Groceries" }.count == 1)
        #expect(names.count == 12)
        #expect(late.category == "Me"); #expect(lateSplit.splitParts.map(\.category) == ["Groceries", "Me"])
        #expect(try !tidy())     // settled
    }
    @Test func theStarterBudgetLeavesOutWhatIsKnownToBeGone() throws {
        context.insert(LineChange(kind: .line, from: "Fun money", to: nil, removed: true)); context.insert(LineChange(kind: .goal, from: "Peace Number", to: nil, removed: true))
        StarterBudget.insert(into: context)
        let names = try all(BudgetCategory.self).map(\.name)
        #expect(names.count == 12); #expect(!names.contains("Fun money")); #expect(try all(SavingsGoal.self).isEmpty)
    }
    /// A fully customized budget (every starter line renamed or deleted) still syncing down must not come back as the
    /// untouched starter set: that would silently resurrect names the person already got rid of.
    @Test func aFullyCustomizedStarterBudgetInsertsNothing() throws {
        for name in StarterBudget.lineNames { context.insert(LineChange(kind: .line, from: name, to: name == "Giving" ? "Charity" : nil, removed: name != "Giving")) }
        StarterBudget.insert(into: context)
        #expect(try all(BudgetCategory.self).isEmpty)
    }
    @Test func theStarterNamesAreWhatIsReallySeeded() throws {
        StarterBudget.insert(into: context)
        #expect(Set(try all(BudgetCategory.self).map(\.name)) == StarterBudget.lineNames)
        #expect(try all(SavingsGoal.self).map(\.name) == [StarterBudget.goalName])
    }
    @Test func aNameUsedAgainIsANewLine() throws {
        let fuel = line("Fuel"); BudgetEditor.rename(fuel, to: "Gas", in: context)
        let new = line("Fuel"); new.addedByHand = true; BudgetEditor.takeName("Fuel", in: context); try context.save()
        let entry = tx(10, "Fuel")
        #expect(try !tidy()); #expect(entry.category == "Fuel"); #expect(try all(BudgetCategory.self).count == 2)
        // And back again: the old name is the live one, so nothing points away from it.
        BudgetEditor.rename(new, to: "Diesel", in: context); BudgetEditor.rename(new, to: "Fuel", in: context); try context.save()
        #expect(try all(LineChange.self).history().current("Fuel") == "Fuel"); #expect(try all(LineChange.self).history().current("Diesel") == "Fuel")
    }
    @Test func aNewLineTakesOverEntriesHoweverTheyWereCapitalized() throws {
        let old = line("Groceries"); _ = line("Fun")
        let whole = tx(20, "Groceries"), part = tx(50, "Fun", split: [("Groceries", 1000)]), work = tx(5, "Groceries", scope: "business")
        BudgetEditor.delete(old, movingTo: nil, in: context)
        _ = line("groceries"); BudgetEditor.takeName("groceries", in: context); try context.save()
        #expect(try all(LineChange.self).isEmpty)
        #expect(whole.category == "groceries"); #expect(BudgetEditor.usesLine(part, "groceries")); #expect(work.category == "Groceries")
        #expect(try !tidy())
    }
    // MARK: The plan in months gone by

    /// A budget in use since last spring.
    private func used(_ name: String, _ limit: Double, kind: LineKind = .everyday) -> BudgetCategory { let made = line(name, limit, kind: kind); made.createdAt = month(-8); return made }
    private func month(_ offset: Int) -> Date { Calendar.books.date(byAdding: .month, value: offset, to: Calendar.books.startOfMonth(for: .now))! }
    private func planned(_ offset: Int) throws -> [String: Double] {
        let lines = try all(BudgetCategory.self), key = Calendar.books.monthKey(for: month(offset))
        return Dictionary(uniqueKeysWithValues: lines.map(\.planLine).planned(in: key, removed: NetAssignment.deletedLines(besides: lines).map(\.line)).map { ($0.name, $0.monthlyLimit) })
    }
    private func leftOver() throws -> Double {
        NetAssignment.carry(entries: try all(Transaction.self).ledgerEntries, categories: try all(BudgetCategory.self), allocations: [], taxPayments: [], settings: nil).money
    }
    private func paid(_ net: Double, _ spent: [(String, Double)]) {
        for back in 1...6 {
            context.insert(Transaction(title: "Pay", amount: net, date: month(-back).addingTimeInterval(86_400), category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net"))
            for (name, amount) in spent { context.insert(Transaction(title: "Shop", amount: amount, date: month(-back).addingTimeInterval(3 * 86_400), category: name, ledgerScope: "personal")) }
        }
    }

    @Test func anEditCountsFromThisMonthOn() throws {
        let rent = used("Rent", 3000, kind: .fixed), food = used("Food", 2000)
        paid(6000, [("Rent", 3000), ("Food", 2000)]); try context.save()
        #expect(try leftOver() == 6000)
        for limit in [3000.0, 2500, 1000] { BudgetEditor.keepPast(of: food); food.monthlyLimit = limit }     // changed their mind twice
        #expect(try planned(-1)["Food"] == 2000); #expect(try planned(0)["Food"] == 1000); #expect(try leftOver() == 6000)
        // A line added today wasn't in those months.
        let car = line("Car", 1000, kind: .fund); BudgetEditor.startPlan(of: car, in: context)
        #expect(try planned(-1)["Car"] == 0); #expect(try planned(0)["Car"] == 1000); #expect(try leftOver() == 6000)
        // A renamed one was, under its new name.
        BudgetEditor.keepPast(of: rent); rent.monthlyLimit = 10; BudgetEditor.rename(rent, to: "Home", in: context); try context.save()
        #expect(try planned(-3)["Home"] == 3000); #expect(try leftOver() == 6000)
    }
    @Test func aBudgetStillBeingSetUpHasNoPast() throws {
        let food = line("Food", 700); BudgetEditor.keepPast(of: food); food.monthlyLimit = 900
        let car = line("Car", 100); BudgetEditor.startPlan(of: car, in: context)
        #expect(food.pastPlansJSON == nil); #expect(car.pastPlansJSON == nil); #expect(try planned(-2) == ["Food": 900, "Car": 100])
    }
    @Test func aDeletedLinesPlanStaysWithItsMonths() throws {
        _ = used("Rent", 3000, kind: .fixed); let food = used("Food", 2000), loan = used("Loan", 400, kind: .fixed), dining = used("Dining", 300)
        paid(5700, [("Rent", 3000), ("Food", 2000), ("Dining", 300)]); try context.save()      // the loan's payments were never recorded
        #expect(try leftOver() == 0)
        BudgetEditor.delete(loan, movingTo: nil, in: context); try context.save()
        #expect(try leftOver() == 0); #expect(try planned(-1)["Loan"] == 400); #expect(try planned(0)["Loan"] == nil)
        BudgetEditor.delete(dining, movingTo: food, in: context); try context.save()
        #expect(try leftOver() == 0); #expect(food.monthlyLimit == 2000); #expect(try planned(-1)["Food"] == 2000); #expect(try planned(-1)["Dining"] == 300); #expect(try planned(0) == ["Rent": 3000, "Food": 2000])
        // The name comes back: it was there then, at its old amount.
        BudgetEditor.takeName("Loan", in: context); let again = line("Loan", 50, kind: .fixed)
        BudgetEditor.startPlan(of: again, in: context); try context.save()
        #expect(try planned(-1).values.reduce(0, +) == 5700); #expect(try planned(-1)["Loan"] == 0); #expect(try planned(0)["Loan"] == 50); #expect(try leftOver() == 0)
    }
    private func carried() throws -> NetCarry.Carry {
        NetAssignment.carry(entries: try all(Transaction.self).ledgerEntries, categories: try all(BudgetCategory.self), allocations: try all(NetAllocation.self), taxPayments: [], settings: nil)
    }
    /// Whatever a line's entries move to, earlier months are as they were: nothing "unspent" appears, and no fund fills up.
    @Test(arguments: [LineKind.everyday, .fixed], [LineKind.everyday, .fixed, .fund]) func movingEntriesLeavesEarlierMonthsAlone(from: LineKind, to: LineKind) throws {
        for logged in [0.0, 250, 400, 700] { for assigned in [false, true] {
            for record in try all(BudgetCategory.self) { context.delete(record) }
            for record in try all(Transaction.self) { context.delete(record) }
            for record in try all(NetAllocation.self) { context.delete(record) }
            for record in try all(LineChange.self) { context.delete(record) }
            _ = used("Rent", 3000, kind: .fixed); _ = used("Food", 1000); let gone = used("Gone", 400, kind: from), dest = used("Dest", 200, kind: to)
            dest.fundBalance = to == .fund ? 600 : 0
            paid(5000, [("Rent", 3000), ("Food", 900), ("Dest", to == .fund ? 0 : 150)] + (logged > 0 ? [("Gone", logged), ("Gone", 35), ("Gone", -35)] : []))
            if assigned, from == .fixed { for back in 1...6 { _ = assign(400, "Gone", .bill, monthsAgo: back) } }
            try context.save()
            let before = try carried(), what = "\(from) to \(to), \(logged) logged, assigned \(assigned)"
            BudgetEditor.delete(gone, movingTo: dest, in: context); try context.save()
            func check(_ step: String) throws {
                let after = try carried()
                #expect(after.money == before.money && after.unspent == before.unspent && after.held == before.held, "\(what), \(step): \(after.money) \(after.unspent) \(after.held), was \(before.money) \(before.unspent) \(before.held)")
            }
            try check("moved")
            // Its name is used again, for something else.
            BudgetEditor.takeName("Gone", in: context); let again = line("Gone", 900, kind: .everyday); BudgetEditor.startPlan(of: again, in: context); try context.save()
            try check("name used again")
            BudgetEditor.rename(dest, to: "Elsewhere", in: context); try context.save()
            let renamed = try carried()
            #expect(renamed.money == before.money && renamed.unspent == before.unspent && renamed.held["Elsewhere"] == before.held["Dest"], "\(what), renamed")
            guard to != .fund else { continue }
            BudgetEditor.delete(dest, movingTo: again, in: context); try context.save()
            try check("moved on")
            BudgetEditor.delete(again, movingTo: nil, in: context); try context.save()
            try check("left")
        } }
    }
    @Test(arguments: [LineKind.everyday, .fixed, .fund]) func aNewLineUnderADeletedOnesNameLeavesEarlierMonthsAlone(kind: LineKind) throws {
        _ = used("Rent", 3000, kind: .fixed); _ = used("Food", 1000); let loan = used("Loan", 400, kind: .fixed), other = used("Other", 100)
        paid(5000, [("Rent", 3000), ("Food", 900), ("Loan", 250), ("Other", 40)]); try context.save()
        let before = try carried()
        BudgetEditor.delete(loan, movingTo: nil, in: context); try context.save()
        #expect(try carried() == before)
        BudgetEditor.takeName("Loan", in: context); let again = line("Loan", 700, kind: kind); BudgetEditor.startPlan(of: again, in: context); try context.save()
        var after = try carried()
        #expect(after.money == before.money && after.unspent == before.unspent && (after.held["Loan"] ?? 0) == 0)
        // Or an existing line takes the name.
        BudgetEditor.delete(again, movingTo: nil, in: context); try context.save()
        BudgetEditor.rename(other, to: "Loan", in: context); try context.save()
        after = try carried()
        #expect(after.money == before.money && after.unspent == before.unspent)
    }
    /// A bill turned into a fund and then deleted: only what was put in the fund is free again.
    @Test func theMonthsAFundWasABillStayThatWay() throws {
        _ = used("Rent", 3000, kind: .fixed); let loan = used("Loan", 400, kind: .fixed); _ = used("Food", 1000)
        paid(4400, [("Rent", 3000), ("Food", 1000)]); try context.save()
        #expect(try leftOver() == 0)
        change(loan, to: .fund); BudgetEditor.delete(loan, movingTo: nil, in: context); try context.save()
        #expect(try leftOver() == 0)
    }
    @Test func twoDevicesDeletingALineCountItsPlanOnce() throws {
        _ = used("Rent", 3000, kind: .fixed); let food = used("Food", 1000), loan = used("Loan", 400)
        paid(4400, [("Rent", 3000), ("Food", 900), ("Loan", 300)]); try context.save()
        let before = try carried(), past = [PastPlan(through: Calendar.books.monthKey(for: month(-1)), line: loan.planLine)].stored
        BudgetEditor.delete(loan, movingTo: food, in: context)
        let other = LineChange(kind: .line, from: "Loan", to: nil, removed: true); other.pastPlansJSON = past; other.changedAt = .now.addingTimeInterval(60); context.insert(other); try context.save()
        #expect(try carried() == before)
    }
    @Test func theWorkbookListsWhatADeletedLinePlanned() throws {
        _ = used("Rent", 3000, kind: .fixed); let food = used("Food", 1000), dining = used("Dining", 321), gym = used("Gym", 57)
        paid(4400, [("Rent", 3000), ("Food", 900), ("Dining", 300)]); try context.save()
        BudgetEditor.delete(dining, movingTo: nil, in: context); BudgetEditor.delete(gym, movingTo: food, in: context); try context.save()
        let text = String(decoding: XLSXExporter.makeWorkbook(transactions: try all(Transaction.self), categories: try all(BudgetCategory.self), trips: [], bookings: [], reportMonth: month(-1).addingTimeInterval(20 * 86_400)), as: UTF8.self)
        for expected in ["Deleted since", "<v>321.0</v>", "<v>21.0</v>", "<v>1057.0</v>"] { #expect(text.contains(expected), "\(expected)") }
    }
    /// As the line's form does it.
    private func change(_ line: BudgetCategory, to kind: LineKind, limit: Double? = nil, balance: Double? = nil) {
        BudgetEditor.edit(in: context) {
            let before = line.kind, held = line.isFund ? line.fundBalance : nil
            BudgetEditor.keepPast(of: line); line.isFund = kind == .fund; line.isFlexible = kind == .everyday
            if let limit { line.monthlyLimit = limit }
            if kind == .fund, let balance { line.fundBalance = balance }
            BudgetEditor.kindChanged(line, from: before, in: context)
            if kind == .fund { BudgetEditor.balanceTyped(line, was: held, in: context) }
        }
    }
    private func assigned(_ name: String) throws -> Double { try all(NetAllocation.self).filter { $0.target == name }.reduce(0) { $0 + $1.amount } }
    /// Net assigned to a line that needs less now can be assigned again, but for what was spent.
    @Test(arguments: [0.0, 170]) func loweringALineFreesWhatItNoLongerNeeds(spent: Double) throws {
        let rent = used("Rent", 200, kind: .fixed), food = used("Food", 500), fun = used("Fun", 200), power = used("Power", 50, kind: .fixed)
        func purchase(_ amount: Double, _ name: String) { if amount > 0 { context.insert(Transaction(title: "Shop", amount: amount, date: .now, category: name, ledgerScope: "personal")) } }
        purchase(spent, "Rent"); purchase(spent, "Food")
        _ = assign(150, "Rent", .bill); _ = assign(50, "Rent", .bill); _ = assign(700, NetAllocator.flexibleName, .flexible); _ = assign(80, "Power", .planned)
        BudgetEditor.edit(in: context) { BudgetEditor.keepPast(of: rent); rent.monthlyLimit = 100 }
        #expect(try assigned("Rent") == max(100, spent) && assigned(NetAllocator.flexibleName) == 700 && assigned("Power") == 80)       // more than it needed, but by choice
        BudgetEditor.edit(in: context) { BudgetEditor.keepPast(of: food); food.monthlyLimit = 400 }
        #expect(try assigned(NetAllocator.flexibleName) == 600)
        BudgetEditor.edit(in: context) { BudgetEditor.keepPast(of: food); food.monthlyLimit = 450 }     // raised again: nothing to free
        #expect(try assigned(NetAllocator.flexibleName) == 600 && assigned("Rent") == max(100, spent))
        BudgetEditor.delete(fun, movingTo: nil, in: context); #expect(try assigned(NetAllocator.flexibleName) == 450)
        BudgetEditor.delete(power, movingTo: rent, in: context); #expect(try assigned("Rent") == max(100, spent))
        change(rent, to: .fund, balance: 0); #expect(try assigned("Rent") == spent)
    }
    @Test func aFundThatBecomesABillKeepsOnlyWhatTheBillNeeds() throws {
        _ = used("Rent", 1000, kind: .fixed); let trip = used("Trip", 100, kind: .fund); _ = assign(100, "Trip", .fund); _ = assign(60, "Trip", .extra); trip.fundBalance = 160
        change(trip, to: .fixed); #expect(try assigned("Trip") == 100 && all(NetAllocation.self).allSatisfy { $0.kind == "planned" })
        change(trip, to: .fund, balance: 0); #expect(try assigned("Trip") == 0)      // its balance says nothing's in it
    }
    private enum FundEnd: String, CaseIterable { case deleted, intoBill, intoEveryday, intoFund, becomesBill, becomesEveryday }
    /// However a fund ends, no money is lost: what it held is free again, in another fund, or still in the goal of its name.
    @Test(arguments: FundEnd.allCases.map(\.rawValue), [false, true]) func aFundsMoneyIsNeverLost(end: String, hasGoal: Bool) throws {
        let end = try #require(FundEnd(rawValue: end))
        for repair in [0.0, 500, 1200, 1700] { for assigned in [false, true] { for opening in [0.0, 2000] { for typed in [false, true] {
            for record in try all(BudgetCategory.self) { context.delete(record) }
            for record in try all(Transaction.self) { context.delete(record) }
            for record in try all(NetAllocation.self) { context.delete(record) }
            for record in try all(LineChange.self) { context.delete(record) }
            for record in try all(SavingsGoal.self) { context.delete(record) }
            let rent = used("Rent", 3000, kind: .fixed), food = used("Food", 2000), car = used("Car", 200, kind: .fund), trip = used("Trip", 100, kind: .fund)
            paid(5500, [("Rent", 3000), ("Food", 2000)])
            if repair > 0 { context.insert(Transaction(title: "Garage", amount: repair, date: month(-1).addingTimeInterval(9 * 86_400), category: "Car", ledgerScope: "personal")) }
            if assigned { for back in 1...6 { _ = assign(200, "Car", .fund, monthsAgo: back); _ = assign(100, "Trip", .fund, monthsAgo: back) }; trip.fundBalance = 600; car.fundBalance = 1200 + opening } else { car.fundBalance = opening }
            if typed, opening > 0 { car.fundBalance = max(0, opening + 1200 - repair); car.fundBalanceDate = month(0).addingTimeInterval(-86_400); car.fundPaid = [Calendar.books.monthKey(for: month(-1)): repair] }
            if hasGoal { context.insert(SavingsGoal(name: "Car", target: 5000, saved: car.fundBalance, targetDate: .now)) }
            try context.save()
            let before = try carried(), what = "\(end), goal \(hasGoal), repair \(repair), assigned \(assigned), opening \(opening), typed \(typed)"
            func total(_ carry: NetCarry.Carry) -> Double { carry.money + carry.unspent + carry.held.values.reduce(0, +) }
            switch end {
            case .deleted: BudgetEditor.delete(car, movingTo: nil, in: context)
            case .intoBill: BudgetEditor.delete(car, movingTo: rent, in: context)
            case .intoEveryday: BudgetEditor.delete(car, movingTo: food, in: context)
            case .intoFund: BudgetEditor.delete(car, movingTo: trip, in: context)
            case .becomesBill, .becomesEveryday: change(car, to: end == .becomesBill ? .fixed : .everyday)
            }
            try context.save()
            let after = try carried(), note = "\(what): \(after.money) \(after.unspent) \(after.held), was \(before.money) \(before.unspent) \(before.held)"
            if hasGoal {
                // The goal holds what was moved there. What only the plan put in the fund is in nobody's balance: it's free.
                let gained = after.money - before.money, held = before.held["Car"] ?? 0
                #expect(gained > -0.011 && gained < held + 0.011, "\(note)")
                if opening == 0 { #expect(abs(gained - (assigned ? 0 : held)) < 0.011, "\(note)") }
            }
            else { #expect(after.money >= before.money - 0.011, "\(note)") }
            if opening == 0, !hasGoal { #expect(abs(total(after) - total(before)) < 0.011, "\(note)") }
            #expect(abs((after.held["Trip"] ?? 0) - (before.held["Trip"] ?? 0)) < 0.011 || end == .intoFund, "\(note)")
            #expect(after.money <= 6 * 500 - (opening == 0 ? repair : 0) + 0.011, "\(note)")
        } } } }
    }
    @Test func editingABillPaidEarlyLeavesItPaid() throws {
        let rent = used("Rent", 1000, kind: .fixed); _ = used("Food", 500); rent.dueDay = 2
        paid(5000, [("Food", 500)])
        for back in 1...7 { context.insert(Transaction(title: "Rent", amount: 1000, date: month(-back + 1).addingTimeInterval(-2 * 86_400), category: "Rent", ledgerScope: "personal")) }
        try context.save()
        #expect(try carried().paidAhead == ["Rent": 1000])
        BudgetEditor.keepPast(of: rent); rent.dueDay = 15; rent.monthlyLimit = 2100; try context.save()
        #expect(try carried().paidAhead == ["Rent": 1000])
    }
    /// What the plan put in a fund wasn't spent: deleting the fund frees it.
    @Test func aDeletedFundsMoneyIsFreeAgain() throws {
        _ = used("Rent", 3000, kind: .fixed); let car = used("Car", 500, kind: .fund), trip = used("Trip", 100, kind: .fund)
        paid(3600, [("Rent", 3000)]); try context.save()
        #expect(try leftOver() == 0)
        BudgetEditor.delete(trip, movingTo: car, in: context); try context.save()
        #expect(try leftOver() == 0); #expect(try planned(-1)["Car"] == 500 && planned(-1)["Trip"] == 100)
        BudgetEditor.delete(car, movingTo: nil, in: context); try context.save()
        #expect(try leftOver() == 3600)
    }
    @Test func olderNamesFollowTheLineWhenItsNameIsUsedAgain() throws {
        let food = line("Groceries"), dining = line("Dining")
        BudgetEditor.rename(food, to: "Food", in: context); BudgetEditor.rename(food, to: "Food & home", in: context); BudgetEditor.rename(dining, to: "Food", in: context); try context.save()
        let late = tx(20, "Groceries"), later = tx(30, "Dining")
        _ = try tidy()
        #expect(late.category == "Food & home"); #expect(later.category == "Food")
    }

    @Test func siriAndOldNamesFindTheRenamedLine() throws {
        let personal = line("Personal"), fuel = line("Fuel"); _ = line("Aardvark")
        BudgetEditor.rename(personal, to: "Me", in: context); BudgetEditor.rename(fuel, to: "Gas", in: context); try context.save()
        let history = try all(LineChange.self).history(), lines = try all(BudgetCategory.self)
        #expect(LogExpenseIntent.resolveCategory(nil, in: lines, history: history)?.0 == "Me")
        #expect(LogExpenseIntent.resolveCategory("fuel", in: lines, history: history)?.0 == "Gas")
        #expect(LogExpenseIntent.resolveCategory("travel", in: lines, history: history)?.1 == "business")
        #expect(LogExpenseIntent.resolveCategory("nonsense", in: lines, history: history) == nil)
    }

    @Test func theWorkbookHonorsSplitsAndMileage() throws {
        let day = Calendar.current.date(from: DateComponents(year: 2026, month: 8, day: 10, hour: 12))!, job = UUID()
        _ = line("Groceries", 500); _ = line("Health", 200)
        let shop = tx(100, "Groceries", split: [("Health", 3999)]); shop.date = day
        let gross = Transaction(title: "Smith", amount: 5000, date: day, category: "Intervention income", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: job); context.insert(gross)
        let booking = BookedJob(title: "Smith", expectedGross: 5000, expectedNet: 3000, expectedDate: day); booking.status = "paid"; booking.paidJobID = job; context.insert(booking)
        let trip = MileageTrip(date: day, miles: 100, isRoundTrip: true, purpose: "Client visit", destination: "Salem", jobID: booking.id); context.insert(trip)
        let text = String(decoding: XLSXExporter.makeWorkbook(transactions: try all(Transaction.self), categories: try all(BudgetCategory.self), trips: [trip], bookings: [booking], reportMonth: day), as: UTF8.self)
        for expected in ["Shop (part 1 of 2)", "<v>60.01</v>", "<v>39.99</v>", "<v>439.99</v>", "<v>160.01</v>", "Client visit", "Salem", "76¢", "<v>76.0</v>", "Car and truck expenses", "<v>4924.0</v>", "Mileage deduction"] { #expect(text.contains(expected), "\(expected)") }
        // Cash is untouched: the business kept all it received.
        #expect(text.contains("Retained in business</t></is></c><c r=\"B6\" s=\"2\"><v>5000.0</v>"))
    }
    /// Markup with an accent or emoji mark right after it is one character to Swift. It's still markup in the file.
    @Test(arguments: ["A & B", "A &\u{FE0F} B", "A &\u{0301} B", "A <\u{FE0F}b> \"\u{0301}c", "A\u{0} & B"]) func aWorkbookIsValidWhateverTheText(title: String) {
        let parser = XMLParser(data: Data("<t a=\"\(XLSXExporter.escape(title))\">\(XLSXExporter.escape(title))</t>".utf8)); #expect(parser.parse(), "\(title.unicodeScalars.map(\.value))")
    }
    /// Driven in December for a job that pays in January, and a December refund of a November purchase: as the app shows them.
    @Test func theWorkbookAgreesWithTheAppAcrossMonths() throws {
        func on(_ y: Int, _ m: Int, _ d: Int) -> Date { Calendar.current.date(from: DateComponents(year: y, month: m, day: d, hour: 12))! }
        func workbook(_ month: Date) throws -> String {
            String(decoding: XLSXExporter.makeWorkbook(transactions: try all(Transaction.self), categories: try all(BudgetCategory.self), trips: try all(MileageTrip.self), bookings: [], reportMonth: month), as: UTF8.self)
        }
        _ = line("Groceries", 700)
        for (amount, date) in [(300.0, on(2026, 11, 20)), (500, on(2026, 12, 5)), (-100, on(2026, 12, 3))] { tx(amount, "Groceries").date = date }
        #expect(try workbook(on(2026, 12, 20)).contains("<v>700.0</v></c><c r=\"D2\" s=\"2\"><v>500.0</v>"))
        let job = UUID()
        context.insert(Transaction(title: "Smith", amount: 8000, date: on(2027, 1, 6), category: "Intervention income", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: job))
        context.insert(MileageTrip(date: on(2026, 12, 28), miles: 400, isRoundTrip: false, purpose: "Client visit", destination: "Bend", jobID: job)); try context.save()
        let january = try workbook(on(2027, 1, 20))
        #expect(january.contains("<v>304.0</v>") && january.contains("<v>7696.0</v>"))       // 400 × 76¢, and what's left
        #expect(!january.contains("Client visit"))                                              // the mileage log is by the trip's year
    }
    @Test func lastYearsTaxIsKeptWithItsYear() {
        let settings = FinanceSettings(); settings.priorYearTax = 8000; settings.priorYearHighIncome = true      // typed in 2026
        #expect(settings.taxProfile(for: 2026).priorYearTax == 8000 && settings.taxProfile(for: 2027).priorYearTax == 0 && !settings.taxProfile(for: 2027).priorYearHighIncome)
        settings.setPrior(tax: 30_000, for: 2027)
        #expect(settings.taxProfile(for: 2027).priorYearTax == 30_000 && !settings.taxProfile(for: 2027).priorYearHighIncome && settings.taxProfile(for: 2026).priorYearTax == 0)
        let other = FinanceSettings(); other.priorYearTax = 5000; other.absorb(settings)
        #expect(other.priorYearTax == 30_000 && other.priorTaxYear == 2026)
        settings.absorb({ let old = FinanceSettings(); old.priorYearTax = 5000; old.priorYearHighIncome = true; return old }())
        #expect(settings.priorYearTax == 30_000 && !settings.priorYearHighIncome)
        // The amount typed before the year was kept, and the same year's switch on another device: both stay, whichever is kept.
        for swapped in [false, true] {
            let amount = FinanceSettings(), high = FinanceSettings(); amount.priorYearTax = 18_000; high.setPrior(highIncome: true, for: 2026)
            let (kept, gone) = swapped ? (high, amount) : (amount, high); kept.absorb(gone)
            #expect(kept.taxProfile(for: 2026).priorYearTax == 18_000 && kept.taxProfile(for: 2026).priorYearHighIncome)
        }
    }
    @Test func pausedThingsStartWaiting() throws {
        let item = PauseItem(title: "Shoes", amount: 90); context.insert(item); try context.save()
        #expect(item.status == PausePolicy.Status.waiting.rawValue); #expect(item.decidedAt == nil)
    }
}
