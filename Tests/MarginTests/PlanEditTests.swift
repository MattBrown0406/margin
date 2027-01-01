import Foundation
import SwiftData
import Testing
@testable import Margin

private struct Rng: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

/// Whatever is done to the plan's lines, the money is all still there.
@MainActor @Suite struct PlanEditTests {
    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }
    init() throws { container = try ModelContainer(for: MarginStore.schema, configurations: [ModelConfiguration(schema: MarginStore.schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]) }

    private func all<T: PersistentModel>(_ type: T.Type) throws -> [T] { try context.fetch(FetchDescriptor<T>()) }
    private func month(_ offset: Int) -> Date { Calendar.books.date(byAdding: .month, value: offset, to: Calendar.books.startOfMonth(for: .now))! }
    private func key(_ offset: Int) -> String { Calendar.books.monthKey(for: month(offset)) }
    @discardableResult private func line(_ name: String, _ limit: Double, _ kind: LineKind = .everyday, balance: Double = 0) -> BudgetCategory {
        let line = BudgetCategory(name: name, icon: "circle", monthlyLimit: limit, colorHex: "000000", isFlexible: kind == .everyday, isFund: kind == .fund, fundBalance: balance)
        line.createdAt = month(-9); context.insert(line); return line
    }
    @discardableResult private func buy(_ amount: Double, _ category: String, _ back: Int, day: Int = 5, split: [(String, Int)] = []) -> Transaction {
        let tx = Transaction(title: "Shop", amount: amount, date: month(-back).addingTimeInterval(Double(day) * 86_400), category: category, ledgerScope: "personal")
        tx.splitsJSON = PurchaseSplit.encode(split.map { SplitPart(category: $0.0, cents: $0.1) }, scope: "personal"); context.insert(tx); return tx
    }
    /// (This month's on the 1st, so it's here whatever day the tests run.)
    private func net(_ amount: Double, _ back: Int) { context.insert(Transaction(title: "Pay", amount: amount, date: month(-back).addingTimeInterval(back == 0 ? 0 : 86_400), category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net")) }
    private func give(_ amount: Double, _ fund: BudgetCategory, _ back: Int, _ kind: String = "fund") {
        let date = month(-back).addingTimeInterval(9 * 86_400)
        context.insert(NetAllocation(batchID: UUID(), date: date, monthStart: kind == "rollover" ? month(-back - 1) : month(-back), target: fund.name, kind: kind, amount: amount)); fund.fundBalance += amount
    }
    private func carried() throws -> NetCarry.Carry {
        try context.save()
        return NetAssignment.carry(entries: try all(Transaction.self).ledgerEntries, categories: try all(BudgetCategory.self), allocations: try all(NetAllocation.self), taxPayments: [], settings: try all(FinanceSettings.self).first)
    }
    private func total(_ carry: NetCarry.Carry) -> Double { ((carry.money + carry.unspent + carry.held.values.reduce(0, +)) * 100).rounded() / 100 }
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
    private func add(_ name: String, _ limit: Double, _ kind: LineKind) -> BudgetCategory {
        let line = BudgetCategory(name: name, icon: "circle", monthlyLimit: limit, colorHex: "000000")
        BudgetEditor.edit(in: context) {
            context.insert(line); BudgetEditor.takeName(name, in: context); line.isFund = kind == .fund; line.isFlexible = kind == .everyday; BudgetEditor.startPlan(of: line, in: context)
            if kind == .fund { BudgetEditor.balanceTyped(line, was: nil, in: context) }
        }
        return line
    }
    private func was(_ line: BudgetCategory, _ kind: LineKind, _ limit: Double, through back: Int) {
        line.pastPlansJSON = [PastPlan(through: key(-back), line: PlanLine(name: line.name, monthlyLimit: limit, isFlexible: kind == .everyday, isFund: kind == .fund))].stored
    }

    @Test(arguments: [LineKind.fixed, .everyday]) func aFundMovesIntoOneThatWasSomethingElse(then: LineKind) throws {
        line("Rent", 2000, .fixed); line("Food", 1000); let car = line("Car", 200, .fund), insurance = line("Insurance", 100, .fund); was(insurance, then, 100, through: 3)
        for back in 1...6 { net(3300, back); buy(2000, "Rent", back); buy(1000, "Food", back); if back > 2 { buy(100, "Insurance", back) } }
        let before = try carried(); #expect(before.held["Car"] == 1200)
        BudgetEditor.delete(car, movingTo: insurance, in: context)
        let after = try carried(); #expect(after.held["Insurance"] == 1200 + (before.held["Insurance"] ?? 0)); #expect(total(after) == total(before) && after.money == before.money)
    }
    @Test func aFormerBillsPaymentsArentMoneyInTheNextFund() throws {
        line("Rent", 2000, .fixed); let insurance = line("Insurance", 100, .fixed), car = line("Car repairs", 200, .fund)
        for back in 1...6 { net(2300, back); buy(2000, "Rent", back); buy(100, "Insurance", back); give(200, car, back) }
        let before = try carried(); #expect(before.held["Car repairs"] == 1200)
        change(insurance, to: .fund, balance: 0); BudgetEditor.delete(insurance, movingTo: car, in: context)
        let after = try carried(); #expect(after == before); #expect(car.fundBalance == 1200)
    }
    @Test func aFundThatIsOneAgainCountsOnce() throws {
        line("Rent", 2000, .fixed); line("Food", 1000); let car = line("Car", 200, .fund)
        for back in 1...6 { net(3500, back); buy(2000, "Rent", back); buy(1000, "Food", back); give(200, car, back) }
        let before = try carried(); #expect(total(before) == 3000)
        change(car, to: .fixed); #expect(car.fundBalance == 0); #expect(try carried().money == 3000)
        change(car, to: .fund, balance: car.fundBalance); #expect(total(try carried()) == 3000)
        // Money it had from before Net was recorded isn't Net to assign, and is there again.
        let old = line("Old", 100, .fund, balance: 700); _ = old
        let with = try carried(); change(old, to: .everyday); #expect(old.fundBalance == 700); change(old, to: .fund, balance: old.fundBalance); let after = try carried()
        #expect(after.held["Old"] == 700 && total(after) == total(with), "\(after) not \(with)")
    }
    @Test func sharedReceiptsStayWhereTheyWere() throws {
        line("Rent", 1000, .fixed); let food = line("Food", 700), pets = line("Pets", 150, .fixed)
        for back in 1...6 { net(2500, back); buy(1000, "Rent", back); buy(550, "Food", back, split: [("Pets", 15000)]) }
        let before = try carried(); BudgetEditor.delete(food, movingTo: pets, in: context); #expect(try carried() == before)
    }
    @Test(arguments: ["Auto", "Zebra"]) func deletionsInAChainKeepEveryDollar(bill: String) throws {
        line("Rent", 2000, .fixed); let food = line("Food", 1000), mid = line(bill, 100, .fixed), car = line("Car", 200, .fund, balance: 1500); line("Misc", 400)
        for back in 1...6 { net(4500, back); buy(2000, "Rent", back); buy(300, "Food", back) }; buy(2200, "Car", 3)
        let before = try carried()
        BudgetEditor.delete(car, movingTo: mid, in: context); let first = try carried()
        #expect(first.money >= before.money && first.unspent == before.unspent && total(first) <= total(before))
        BudgetEditor.delete(mid, movingTo: food, in: context); let second = try carried(); #expect(second.money == first.money && second.unspent == first.unspent && second.held == first.held)
    }
    @Test func aNameUsedAgainStartsFresh() throws {
        line("Rent", 2000, .fixed); line("Food", 1000); let car = line("Car", 100, .fund)
        for back in 1...6 { net(3400, back); buy(2000, "Rent", back); buy(600, "Food", back) }; buy(900, "Car", 2)
        BudgetEditor.delete(car, movingTo: nil, in: context); let before = try carried()
        let again = add("Car", 50, .everyday); #expect(try carried() == before)
        change(again, to: .fund, balance: 50); #expect(try carried().held["Car"] == 50)
    }
    @Test(arguments: [false, true]) func aFundFilledBeyondThePayGivesItBack(kindOnly: Bool) throws {
        line("Rent", 1000, .fixed); line("Food", 800); line("Health", 200); let trip = line("Trip", 100, .fund)
        for back in 1...6 { net(2000, back); buy(1000, "Rent", back); buy(800, "Food", back); buy(100, "Health", back); give(100, trip, back) }
        let before = try carried(); #expect(before.held["Trip"] == 600)
        if kindOnly { change(trip, to: .fixed) } else { BudgetEditor.delete(trip, movingTo: nil, in: context) }
        let after = try carried(); #expect(after.money == before.money + 600); #expect(total(after) == total(before))
    }
    @Test func leftoverMovedToAFundComesBackWithIt() throws {
        line("Rent", 1000, .fixed); line("Food", 800); let trip = line("Trip", 100, .fund); line("Gym", 100, .fixed)
        for back in 1...6 { net(2000, back); buy(1000, "Rent", back); buy(600, "Food", back); buy(100, "Gym", back); if back < 6 { give(200, trip, back, "rollover") } }
        let before = try carried(); BudgetEditor.delete(trip, movingTo: nil, in: context); #expect(total(try carried()) == total(before))
    }
    /// The plan was edited in an earlier month too, and those months are followed from there.
    @Test(arguments: ["delete", "merge", "bill"]) func anEarlierEditChangesNothingForALaterOne(edit: String) throws {
        line("Rent", 1000, .fixed); let food = line("Food", 500), trip = line("Trip", 100, .fund), car = line("Car", 50, .fund)
        for back in 1...6 { net(1650, back); buy(1000, "Rent", back); buy(500, "Food", back) }
        let then = month(-3).addingTimeInterval(9 * 86_400)
        for limit in [510.0, 500] { BudgetEditor.edit(in: context, now: then) { BudgetEditor.keepPast(of: food, now: then); food.monthlyLimit = limit } }
        let before = try carried(); #expect(before.held["Trip"] == 600 && before.held["Car"] == 300)
        switch edit {
        case "delete": BudgetEditor.delete(trip, movingTo: nil, in: context)
        case "merge": BudgetEditor.delete(trip, movingTo: car, in: context)
        default: change(trip, to: .fixed)
        }
        let after = try carried(); #expect(after.money == before.money + (edit == "merge" ? 0 : 600) && after.held["Car"] == (edit == "merge" ? 900 : 300), "\(after)")
        #expect(after.freed == (edit == "merge" ? 0 : 600))       // not last month's leftover, so the rollover card can still offer that
    }
    /// A refund goes back to what paid: Net, if the line was a bill or everyday line when it was bought.
    @Test(arguments: ["Rent", "Food"], [false, true]) func aRefundOnALineThatBecameAFund(name: String, refundFirst: Bool) throws {
        let rent = line("Rent", 1000, .fixed), food = line("Food", 500); line("Car", 200, .fund)
        for back in 1...3 { net(1700, back); buy(1000, "Rent", back); buy(500, "Food", back) }
        if refundFirst { buy(-300, name, 0, day: 0) }
        change(name == "Rent" ? rent : food, to: .fund, balance: 0)
        if !refundFirst { buy(-300, name, 0, day: 0) }
        let after = try carried(); #expect(after.money == 300 && after.held["Car"] == 600 && total(after) == 900, "\(after)")
    }
    @Test func aRefundFollowsAFundIntoAnother() throws {
        let rent = line("Rent", 1000, .fixed), car = line("Car", 200, .fund), gym = line("Gym", 100, .fund)
        for back in 1...3 { net(1300, back); buy(1000, "Rent", back) }; buy(50, "Gym", 1)
        BudgetEditor.delete(gym, movingTo: car, in: context); #expect(try carried().held["Car"] == 850)
        buy(-50, "Car", 0, day: 0); #expect(try carried().held["Car"] == 900 && carried().money == 0)
        // A bill's refund, though its purchases are the fund's now, is Net.
        BudgetEditor.delete(rent, movingTo: car, in: context)
        buy(-300, "Car", 0, day: 0); let after = try carried(); #expect(total(after) == 1200 && after.money == 300, "\(after)")
        BudgetEditor.delete(car, movingTo: nil, in: context); #expect(try carried().money == 1200)
    }
    /// Two devices delete the same line, or make different edits, before either hears of the other.
    @Test(arguments: [false, true], [false, true]) func editsOnTwoDevicesCountOnce(hasGoal: Bool, sameEdit: Bool) throws {
        line("Rent", 2000, .fixed); let food = line("Food", 1000), peace = line("Peace", 100, .fund)
        for back in 1...6 { net(3500, back); buy(2000, "Rent", back); buy(1000, "Food", back); give(100, peace, back) }
        if hasGoal { context.insert(SavingsGoal(name: "Peace", target: 5000, saved: 600, targetDate: .now)) }
        let before = try carried(); #expect(before.held["Peace"] == 600)
        // The other device's edit, made without this one's.
        if !sameEdit { BudgetEditor.edit(in: context) { BudgetEditor.keepPast(of: food); food.monthlyLimit = 1100 } }
        let theirs = try all(LineChange.self).first { $0.kind == "month" }?.checkpointJSON
        BudgetEditor.delete(peace, movingTo: nil, in: context); let mine = try carried()
        #expect(mine.money == before.money + (hasGoal ? 0 : 600))
        let copy = LineChange(kind: sameEdit ? .line : .month, from: sameEdit ? "Peace" : key(0), to: nil, removed: sameEdit); copy.changedAt = .now.addingTimeInterval(60)
        if sameEdit { copy.pastPlansJSON = [PastPlan(through: key(-1), line: PlanLine(name: "Peace", monthlyLimit: 100, isFlexible: false, isFund: true))].stored } else { copy.checkpointJSON = theirs }
        context.insert(copy)
        if sameEdit, let record = try all(LineChange.self).first(where: { $0.kind == "month" }) { let twin = LineChange(kind: .month, from: record.fromName, to: nil, removed: false); twin.checkpointJSON = record.checkpointJSON; context.insert(twin) }
        let after = try carried(); #expect(after.money == mine.money && after.held == mine.held, "\(after) not \(mine)")
        _ = BudgetEditor.tidy(lines: try all(BudgetCategory.self), goals: try all(SavingsGoal.self), transactions: try all(Transaction.self), changes: try all(LineChange.self), in: context)
        #expect(try carried().money == mine.money)
        buy(100, "Food", 2); #expect(try carried().money == mine.money - 100)
        #expect(!BudgetEditor.tidy(lines: try all(BudgetCategory.self), goals: try all(SavingsGoal.self), transactions: try all(Transaction.self), changes: try all(LineChange.self), in: context))
    }
    /// A purchase or refund recorded late for an earlier month still counts, whatever became of the plan since.
    @Test func whatIsRecordedLateStillCounts() throws {
        line("Rent", 2000, .fixed); let food = line("Food", 1000), car = line("Car", 200, .fund)
        for back in 1...6 { net(3500, back); buy(2000, "Rent", back); buy(1000, "Food", back) }
        BudgetEditor.delete(car, movingTo: nil, in: context); BudgetEditor.edit(in: context) { BudgetEditor.keepPast(of: food); food.monthlyLimit = 700 }
        #expect(try carried().money == 3000)
        let late = buy(400, "Food", 2); #expect(try carried().money == 2600)
        context.delete(late); #expect(try carried().money == 3000)
        net(1000, 3); #expect(try carried().money == 4000)
    }
    @Test func theTaxLineCanBeAnother() throws {
        line("Rent", 2000, .fixed); line("Tax reserve", 300, .fixed); line("IRS", 100, .fixed); let settings = FinanceSettings(); context.insert(settings)
        for back in 1...6 { net(2700, back); buy(2000, "Rent", back); buy(100, "IRS", back); context.insert(NetAllocation(batchID: UUID(), date: month(-back), monthStart: month(-back), target: "Tax reserve", kind: "tax", amount: 300)) }
        let before = try carried(); BudgetEditor.edit(in: context) { settings.taxLineName = "IRS" }
        let after = try carried(); #expect(after.money == before.money && total(after) == total(before), "\(after) not \(before)")
    }

    /// Three months that came out even, with $600 in the fund, and this month's $1,900 all assigned.
    private func assignedMonth() -> (rent: BudgetCategory, food: BudgetCategory, trip: BudgetCategory) {
        let rent = line("Rent", 1000, .fixed), food = line("Food", 500), trip = line("Trip", 200, .fund); line("Fun", 200)
        for back in 1...3 { net(1900, back); buy(1000, "Rent", back); buy(500, "Food", back); buy(200, "Fun", back); give(200, trip, back) }
        context.insert(Transaction(title: "Pay", amount: 1900, date: month(0), category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net"))
        for (amount, target, kind) in [(1000.0, "Rent", "planned"), (700, NetAllocator.flexibleName, "flexible"), (200, "Trip", "fund")] { context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: target, kind: kind, amount: amount)) }
        trip.fundBalance += 200; return (rent, food, trip)
    }
    private func left() throws -> Double { try context.save(); return (NetAssignment.leftToAssign(in: context) * 100).rounded() / 100 }

    /// What was spent this month is never offered again, whatever becomes of the line it was spent on.
    @Test func moneySpentIsntLeftToAssign() throws {
        let (_, food, trip) = assignedMonth(); #expect(try left() == 0)
        buy(500, "Trip", 0, day: 0); #expect(try left() == 0)
        BudgetEditor.delete(trip, movingTo: nil, in: context); #expect(try left() == 300)      // of 800
        buy(400, "Food", 0, day: 0); #expect(try left() == 300)
        BudgetEditor.delete(food, movingTo: nil, in: context); #expect(try left() == 400)      // and 100 of 500
    }
    @Test func aSpentFundMadeABillLeavesTheRest() throws {
        let (_, _, trip) = assignedMonth(); buy(500, "Trip", 0, day: 0); change(trip, to: .fixed); #expect(try left() == 300)
    }
    @Test func aPaidBillThatsDeletedLeavesNothing() throws {
        let (rent, _, _) = assignedMonth(); buy(1000, "Rent", 0, day: 0); BudgetEditor.delete(rent, movingTo: nil, in: context); #expect(try left() == 0)
    }
    /// What was paid stays paid: the new fund starts with what its balance says, and the rest can be assigned.
    @Test func aPartlyPaidBillMadeAFundLeavesTheRest() throws {
        let (rent, _, _) = assignedMonth(); buy(288, "Rent", 0, day: 0); let before = total(try carried())
        change(rent, to: .fund, balance: 0); #expect(try left() == 712); #expect(rent.fundBalance == 0); #expect(try total(carried()) == before)
        #expect(try all(NetAllocation.self).filter { $0.target == "Rent" }.map(\.amount) == [288])
    }
    /// What an everyday line spent was paid from the Net the everyday lines share. Made a fund or a bill, it isn't free to assign again.
    @Test(arguments: [LineKind.fund, .fixed], [150.0, 340]) func aSpentEverydayLineMadeSomethingElseLeavesWhatItPaid(to kind: LineKind, spent: Double) throws {
        _ = assignedMonth(); let everyday = try all(BudgetCategory.self).filter(\.isFlexible), fun = try #require(everyday.first), others = everyday.dropFirst().reduce(0) { $0 + $1.monthlyLimit }
        let pot = others + fun.monthlyLimit; buy(spent, fun.name, 0, day: 0); let before = total(try carried()); #expect(try left() == 0)
        change(fun, to: kind, balance: 0)
        let own = kind == .fund ? spent : max(spent, fun.monthlyLimit), rest = min(others, pot - own)
        #expect(try all(NetAllocation.self).filter { $0.target == fun.name }.reduce(0) { $0 + $1.amount } == own)
        #expect(try all(NetAllocation.self).filter { $0.target == NetAllocator.flexibleName }.reduce(0) { $0 + $1.amount } == rest)
        #expect(try left() == pot - own - rest); #expect(try total(carried()) == before)
    }
    /// Nothing was assigned yet: the Net that paid for it isn't there to fill the new fund and be left over as well.
    @Test(arguments: [LineKind.everyday, .fixed]) func aSpentLineMadeAFundCountsWhatNetPaid(was kind: LineKind) throws {
        _ = assignedMonth(); for allocation in try all(NetAllocation.self).filter({ $0.monthKey == key(0) }) { context.delete(allocation) }
        let line = try #require(try all(BudgetCategory.self).first { $0.kind == kind }), limit = line.monthlyLimit; buy(150, line.name, 0, day: 0); #expect(try left() == 1900)
        change(line, to: .fund, balance: 0)
        context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: line.name, kind: "fund", amount: limit)); line.fundBalance += limit
        #expect(try left() == 1900 - limit - 150)
    }
    /// Undoing the assignment that paid for it doesn't offer it again.
    @Test func undoingWhatANewFundSpentGivesNothingBack() throws {
        let (rent, _, _) = assignedMonth(); buy(288, "Rent", 0, day: 0); change(rent, to: .fund, limit: 0, balance: 0); #expect(try left() == 712)
        let paid = try #require(try all(NetAllocation.self).first { $0.target == "Rent" && $0.monthKey == key(0) }); BudgetEditor.takenBack(paid, in: context); context.delete(paid)
        #expect(try left() == 712)
    }
    /// Money put in a fund by hand, then taken back after the balance was typed again: the fund's own money paid for what was bought from it.
    @Test func undoingWhatWasPutInAFundByHandGivesItAllBack() throws {
        line("Rent", 1000, .fixed); let car = line("Car", 0, .fund, balance: 300); car.fundBalanceDate = month(-1); net(2000, 0); try context.save()
        func at(_ day: Double) -> Date { month(0).addingTimeInterval(day * 86_400 + 43_200) }
        let before = try left()
        BudgetEditor.edit(in: context, now: at(4)) { car.fundBalance = 400; let moved = BudgetEditor.recordMoved(100, to: "Car", left: before, in: context, now: at(4)); BudgetEditor.balanceTyped(car, was: 300, moved: moved, in: context, now: at(4)) }
        buy(50, "Car", 0, day: 9)
        BudgetEditor.edit(in: context, now: at(10)) { car.fundBalance = 350; BudgetEditor.balanceTyped(car, was: 400, in: context, now: at(10)) }
        #expect(try left() == before - 100)
        for allocation in try all(NetAllocation.self) { BudgetEditor.takenBack(allocation, in: context); context.delete(allocation) }
        #expect(try left() == before)
    }
    /// Everything was assigned, most of it to a fund, and then a bill was paid that nothing was assigned to: the fund has that much less. (Bills
    /// of the month before that were never recorded were most likely paid, so their money isn't there for it.)
    @Test func aBillPaidFromWhatWasAssignedElsewhereCounts() throws {
        line("Rent", 1000, .fixed); line("Gym", 65, .fixed); let trip = line("Trip", 100, .fund)
        net(2000, 2); net(2000, 1); buy(1000, "Rent", 1, day: 12); buy(65, "Gym", 1, day: 20); give(100, trip, 1); give(1735, trip, 1, "extra")
        context.insert(NetAllocation(batchID: UUID(), date: month(-1).addingTimeInterval(9 * 86_400), monthStart: month(-1), target: "Rent", kind: "planned", amount: 1000))
        let carry = try carried(); #expect(total(carry) == 2000 - 1165 + 100 + 2000 - 1065); #expect(carry.money == 0)
    }
    /// Another line chosen for taxes: what was assigned for taxes still is, less what the first line's own purchases used. What the new one was
    /// given is for taxes too.
    @Test(arguments: [0.0, 100, 400]) func anotherTaxLineTakesWhatItWasGiven(spent: Double) throws {
        let (rent, _, trip) = assignedMonth(); line("Taxes", 150, .fixed); let settings = FinanceSettings(); settings.taxLineName = "Taxes"; context.insert(settings)
        context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: "Taxes", kind: "tax", amount: 150)); if spent > 0 { buy(spent, "Taxes", 0, day: 0) }
        BudgetEditor.chooseTaxLine(rent.name, settings: settings, in: context); let mine = try all(NetAllocation.self).filter { $0.monthKey == key(0) }
        func sum(_ target: String, _ kind: String) -> Double { mine.filter { $0.target == target && $0.kind == kind }.reduce(0) { $0 + $1.amount } }
        #expect(sum("Taxes", "planned") == min(spent, 150)); #expect(sum("Taxes", "tax") == 0); #expect(sum("Rent", "tax") == 1150 - min(spent, 150)); #expect(sum("Rent", "planned") == 0)
        #expect(settings.taxLineName == rent.name); #expect(sum(trip.name, "fund") == 200)
        #expect(TaxReserve.balance(adjustment: 0, allocations: mine, payments: []) == 1150 - min(spent, 150))
    }
    /// The tax line replaced by a new one: the reserve and what's left to assign are as they were, whether or not some was paid already.
    @Test(arguments: [false, true], [0, 1, 2]) func aReplacedTaxLineKeepsTheReserve(paid: Bool, then: Int) throws {
        let old = line("Tax reserve", 850, .fixed); line("Rent", 1000, .fixed); line("Food", 700); net(2550, 0); let settings = FinanceSettings(); settings.taxLineName = "Tax reserve"; context.insert(settings)
        for (amount, target, kind) in [(850.0, "Tax reserve", "tax"), (1000, "Rent", "planned"), (700, NetAllocator.flexibleName, "flexible")] { context.insert(NetAllocation(batchID: UUID(), date: month(0), monthStart: month(0), target: target, kind: kind, amount: amount)) }
        if paid { context.insert(EstimatedTaxPayment(date: month(0), amount: 850, taxYear: 2026, isState: false, reserveUsed: 850)) }
        func reserve() throws -> Double { TaxReserve.balance(adjustment: settings.taxReserveAdjustment, allocations: try all(NetAllocation.self), payments: try all(EstimatedTaxPayment.self)) }
        let had = try reserve(); #expect(had == (paid ? 0 : 850)); #expect(try left() == 0)
        let new = add("Taxes", 850, .fixed); BudgetEditor.chooseTaxLine("Taxes", settings: settings, in: context); #expect(try reserve() == had); #expect(try left() == 0)
        switch then { case 0: BudgetEditor.delete(old, movingTo: new, in: context); case 1: BudgetEditor.delete(old, movingTo: nil, in: context); default: BudgetEditor.edit(in: context) { BudgetEditor.keepPast(of: old); old.monthlyLimit = 0 } }
        #expect(try reserve() == had); #expect(try left() == 0)
    }
    /// A bill deleted into the tax line: what it was assigned is for taxes, and what's more than that line needs is free.
    @Test func aBillDeletedIntoTheTaxLine() throws {
        let (rent, _, _) = assignedMonth(); let taxes = line("Taxes", 150, .fixed), settings = FinanceSettings(); settings.taxLineName = "Taxes"; context.insert(settings)
        BudgetEditor.delete(rent, movingTo: taxes, in: context); #expect(try left() == 850); #expect(TaxReserve.balance(adjustment: 0, allocations: try all(NetAllocation.self), payments: []) == 150)
    }
    /// A fund and a goal of one name: whichever is deleted first, this month's Net for it is free again once both are gone.
    @Test(arguments: [false, true]) func aFundAndItsGoalDeletedInEitherOrder(goalFirst: Bool) throws {
        let (_, _, trip) = assignedMonth(), goal = SavingsGoal(name: "Trip", target: 2000, targetDate: .now); context.insert(goal)
        for turn in [goalFirst, !goalFirst] { if turn { BudgetEditor.delete(goal, in: context) } else { BudgetEditor.delete(trip, movingTo: nil, in: context) }; try context.save() }
        #expect(try !all(NetAllocation.self).contains { $0.monthKey == key(0) && $0.target == "Trip" })
    }
    /// A refund of what a fund paid for last month, and then the fund made something else and a fund again: the refund is still here.
    @Test(arguments: [200.0, 400, 600], [LineKind.everyday, .fixed]) func aRefundOutlastsTheFundThatPaid(bought: Double, via: LineKind) throws {
        let car = line("Car", 200, .fund); line("Rent", 1000, .fixed); line("Food", 700)
        for back in 1...2 { net(1900, back); buy(1000, "Rent", back); buy(700, "Food", back); give(200, car, back) }
        buy(bought, "Car", 1, day: 12).title = "Repair"; net(1900, 0)
        context.insert(Transaction(title: "Repair", amount: -bought, date: month(0), category: "Car", ledgerScope: "personal"))
        let had = total(try carried()); change(car, to: via); #expect(total(try carried()) == had); let offered = try left()
        change(car, to: .fund, balance: car.fundBalance); #expect(total(try carried()) == had); #expect(try left() == offered)
        BudgetEditor.edit(in: context) { BudgetEditor.keepPast(of: car); car.monthlyLimit = 210 }; #expect(total(try carried()) == had); #expect(try left() == offered)
    }
    /// The same with the fund deleted and its name used again.
    @Test func aRefundOutlastsAFundWhoseNameIsUsedAgain() throws {
        let car = line("Car", 200, .fund); line("Rent", 1000, .fixed)
        for back in 1...2 { net(1200, back); buy(1000, "Rent", back); give(200, car, back) }
        buy(400, "Car", 1, day: 12).title = "Repair"; net(1200, 0)
        context.insert(Transaction(title: "Repair", amount: -400, date: month(0), category: "Car", ledgerScope: "personal")); let had = total(try carried())
        BudgetEditor.delete(car, movingTo: nil, in: context); #expect(total(try carried()) == had); _ = add("Car", 100, .fund); #expect(total(try carried()) == had)
    }
    /// Assigned to the everyday lines past their plan and not spent: it's still here the month after.
    @Test func everydayNetPastThePlanCarriesOver() throws {
        line("Rent", 1000, .fixed); line("Food", 435); net(2000, 1); buy(1000, "Rent", 1); buy(435, "Food", 1)
        for (amount, target, kind) in [(1000.0, "Rent", "planned"), (602, NetAllocator.flexibleName, "flexible")] { context.insert(NetAllocation(batchID: UUID(), date: month(-1).addingTimeInterval(9 * 86_400), monthStart: month(-1), target: target, kind: kind, amount: amount)) }
        let carry = try carried(); #expect(carry.money == 398 && carry.unspent == 167); #expect(total(carry) == 565)
    }
    /// A bill made a fund, money put in it, and a purchase from it refunded in full: the fund still has the money on the 1st.
    @Test func aRefundedPurchaseLeavesTheNewFundWhatItHad() throws {
        let gym = line("Gym", 50, .fund, balance: 50); gym.fundBalanceDate = month(-1).addingTimeInterval(10 * 86_400); line("Rent", 1000, .fixed)
        net(2000, 1); buy(1000, "Rent", 1); buy(134, "Gym", 1, day: 3); buy(84, "Gym", 1, day: 13).title = "Shoes"
        context.insert(NetAllocation(batchID: UUID(), date: month(-1).addingTimeInterval(12 * 86_400), monthStart: month(-1), target: "Gym", kind: "fund", amount: 50))
        context.insert(Transaction(title: "Shoes", amount: -84, date: month(-1).addingTimeInterval(19 * 86_400), category: "Gym", ledgerScope: "personal"))
        let carry = try carried(); #expect(carry.held["Gym"] == 50); #expect(total(carry) == 866)
    }
    /// An everyday line made a fund, and later a refund of what was bought before that: Net gets it, not the fund, on the 1st as well.
    @Test func aRefundFromBeforeTheFundGoesToNet() throws {
        let food = line("Food", 100, .fund); was(food, .everyday, 100, through: 3); food.fundBalanceDate = month(-2).addingTimeInterval(10 * 86_400); line("Rent", 1000, .fixed)
        for back in 1...4 { net(1500, back); buy(1000, "Rent", back) }
        buy(90, "Food", 4, day: 8).title = "Market"; buy(161, "Food", 2, day: 16); give(300, food, 2)
        let without = try carried(); context.insert(Transaction(title: "Market", amount: -90, date: month(-1).addingTimeInterval(12 * 86_400), category: "Food", ledgerScope: "personal"))
        let with = try carried(); #expect(with.held["Food"] == without.held["Food"]); #expect(with.money == without.money + 90)
    }
    /// The purchase refunded wasn't the one the fund paid for: what it couldn't pay is undone first.
    @Test func aRefundFirstUndoesWhatTheFundCouldntPay() throws {
        let gym = line("Gym", 50, .fund, balance: 50); gym.fundBalanceDate = month(-1).addingTimeInterval(10 * 86_400); line("Rent", 1000, .fixed)
        net(2000, 1); buy(1000, "Rent", 1); buy(110, "Gym", 1, day: 13).title = "Shoes"; buy(260, "Gym", 1, day: 15)
        context.insert(NetAllocation(batchID: UUID(), date: month(-1).addingTimeInterval(12 * 86_400), monthStart: month(-1), target: "Gym", kind: "fund", amount: 50))
        context.insert(Transaction(title: "Shoes", amount: -110, date: month(-1).addingTimeInterval(19 * 86_400), category: "Gym", ledgerScope: "personal"))
        let carry = try carried(); #expect(carry.held["Gym"] == 0); #expect(total(carry) == 740)
    }
    /// Spending beyond the fund before its balance was typed doesn't make a later refund Net's: the fund paid for this one.
    @Test func aRefundThisMonthGoesToTheFundThatPaid() throws {
        let car = line("Car", 100, .fund, balance: 300); car.fundBalanceDate = month(-1).addingTimeInterval(5 * 86_400); line("Rent", 1000, .fixed)
        for back in 1...3 { net(2000, back); buy(1000, "Rent", back) }
        buy(500, "Car", 2); buy(200, "Car", 1, day: 13).title = "Tires"
        let without = try carried(); context.insert(Transaction(title: "Tires", amount: -200, date: .now, category: "Car", ledgerScope: "personal"))
        let with = try carried(); #expect(with.held["Car"] == (without.held["Car"] ?? 0) + 200); #expect(with.money == without.money)
    }
    /// A fund that only had what its plan set aside, made an everyday line: overspending after that still counts in full.
    @Test func anEndedFundsPlanIsInTheAccountOnce() throws {
        var state = NetCarry.State(); state.carry.money = 500; state.carry.held = ["Trip": 69]; state.carry.unmoved = ["Trip": 69]; state.fromNet = ["Trip": 69]; state.account = 569
        state.end("Trip", .free); #expect(state.carry.money == 569 && state.account == 569 && state.inPots == 0)
        state.carry.held = ["Car": 100]; state.fromNet = ["Car": 100]; state.inPots = 100; state.end("Car", .free); #expect(state.carry.money == 669 && state.account == 669 && state.inPots == 0)
    }
    /// With no paycheck typed in, the one suggested is used everywhere.
    @Test func theSuggestedPaycheckIsUsed() throws {
        line("Rent", 1300, .fixed); line("Food", 700); for back in 1...2 { net(2000, back); buy(1300, "Rent", back); buy(700, "Food", back) }
        let settings = FinanceSettings(); settings.incomeBuffer = 6000; context.insert(settings); try context.save()
        func funding() throws -> FlexibleFunding? { NetAssignment.funding(entries: try all(Transaction.self).ledgerEntries, categories: try all(BudgetCategory.self), allocations: [], taxPayments: [], settings: settings) }
        let suggested = try funding(); settings.monthlyPaycheck = 2000; #expect(try suggested != nil && suggested == funding())
        settings.incomeBuffer = 0; #expect(try suggested != funding())
        // One only suggested isn't there while the buffer couldn't pay it. One that was typed is.
        let none = try funding(); settings.incomeBuffer = 300; settings.monthlyPaycheck = 0; #expect(try funding() == none); settings.monthlyPaycheck = 2000; #expect(try funding() == suggested)
    }
    /// Many old entries deleted between two edits (typed as well as imported, or a whole line's) aren't ones still on their way from iCloud.
    @Test(arguments: ["duplicates", "a line's"]) func deletingManyOldEntriesBetweenEdits(which: String) throws {
        let rent = line("Rent", 1000, .fixed), gym = line("Gym", 50, .fixed), trip = line("Trip", 100, .fund); line("Food", 500); var extra: [Transaction] = []
        for back in 1...6 {
            net(1900, back); let paid = buy(50, "Gym", back, day: 9); buy(1000, "Rent", back); buy(200, "Food", back); buy(150, "Food", back, day: 8); give(100, trip, back)
            extra += which == "duplicates" ? [buy(200, "Food", back), buy(50, "Food", back, day: 6)] : [paid]
        }
        net(1900, 0); change(rent, to: .fixed, limit: 1010)
        for tx in extra { BudgetEditor.deleting([tx], in: context); context.delete(tx) }
        #expect(try all(LineChange.self).deletedEntries.values.flatMap(\.values).reduce(0, +) == extra.count)
        let before = try carried(), here = try left(), points = try all(LineChange.self).checkpoints
        #expect(before.money == 1500 && before.unspent == 150)      // $250 a month beyond the plan, and what last month's food left
        change(gym, to: .fixed, limit: 60); #expect(try all(LineChange.self).checkpoints != points)
        for limit in [70.0, 80] {
            let after = try carried(); #expect(abs(after.money - before.money) < 0.02 && after.held == before.held); #expect(try left() == here)
            change(gym, to: .fixed, limit: limit)
        }
        #expect(try all(LineChange.self).checkpoints.last?.deleted.values.reduce(0, +) == extra.count)
    }
    /// The fund's balance was typed after it paid for something: undoing what was assigned to it gives back only what's still in it.
    @Test(arguments: [0.0, 500, 700]) func undoingGivesBackWhatTheFundStillHas(bought: Double) throws {
        line("Rent", 1000, .fixed); let trip = line("Trip", 100, .fund); net(1100, 1); buy(1000, "Rent", 1); give(100, trip, 1); net(1700, 0)
        for (amount, name, kind) in [(1000.0, "Rent", "planned"), (100, "Trip", "fund")] { context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: name, kind: kind, amount: amount)) }
        let extra = NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: "Trip", kind: "extra", amount: 500); context.insert(extra); trip.fundBalance += 600; #expect(try left() == 100)
        if bought > 0 { buy(bought, "Trip", 0, day: 0); BudgetEditor.edit(in: context) { let was = trip.fundBalance; trip.fundBalance -= bought; BudgetEditor.balanceTyped(trip, was: was, in: context) } }
        let before = try left(), kept = BudgetEditor.undo([extra], in: context), stays = max(0, bought - 200)
        #expect(kept == (stays > 0 ? ["Trip": stays] : [:])); #expect(try left() == before + 500 - stays); #expect(trip.fundBalance == max(0, 200 - bought))
    }
    /// Net put in the fund by hand and spent isn't there to give back either, whether or not the balance was typed again.
    @Test(arguments: [0.0, 600, 350], [false, true]) func undoingWhatWasPutInByHandLeavesWhatWasSpent(bought: Double, typed: Bool) throws {
        line("Rent", 1000, .fixed); let car = line("Car", 0, .fund, balance: 200); car.fundBalanceDate = month(-1); net(2650, 0); let start = try left()
        BudgetEditor.edit(in: context) { car.fundBalance = 600; let moved = BudgetEditor.recordMoved(400, to: "Car", left: start, in: context); BudgetEditor.balanceTyped(car, was: 200, moved: moved, in: context) }
        #expect(try left() == start - 400); if bought > 0 { context.insert(Transaction(title: "Car", amount: bought, date: .now, category: "Car", ledgerScope: "personal")) }
        if typed, bought > 0 { BudgetEditor.edit(in: context) { car.fundBalance = 600 - bought; BudgetEditor.balanceTyped(car, was: 600, in: context) } }
        // Undone again, as the button is still there while part of it stays: nothing more comes back.
        for again in [false, true] {
            let kept = BudgetEditor.undo(try all(NetAllocation.self), in: context), stays = max(0, 400 - (600 - bought))
            #expect(kept == (typed && stays > 0 ? ["Car": stays] : [:])); #expect(try left() == start - stays, "\(again)"); #expect(car.fundBalance == (typed ? max(0, 200 - bought) : 200))
        }
    }
    /// One raise that's part plan and part extra, or two raises: together they give back what the fund still has, once.
    @Test(arguments: [[600.0], [400, 600]]) func undoingWhatWasPutInByHandInParts(raises: [Double]) throws {
        line("Rent", 1000, .fixed); let car = line("Car", 200, .fund, balance: 200); car.fundBalanceDate = month(-1); net(2650, 0); let start = try left()
        func type(_ balance: Double, fromNet: Bool) throws {
            let was = car.fundBalance, here = try left()
            BudgetEditor.edit(in: context) { car.fundBalance = balance; let moved = fromNet ? BudgetEditor.recordMoved(balance - was, to: "Car", left: here, in: context) : 0; BudgetEditor.balanceTyped(car, was: was, moved: moved, in: context) }
        }
        for raise in raises { try type(raise, fromNet: true) }
        #expect(try all(NetAllocation.self).count == 2); #expect(try left() == start - 400)
        context.insert(Transaction(title: "Car", amount: 500, date: .now, category: "Car", ledgerScope: "personal")); try type(100, fromNet: false)
        for _ in 1...3 { for batch in Dictionary(grouping: try all(NetAllocation.self), by: \.batchID).values { BudgetEditor.undo(batch, in: context) }; #expect(try left() == start - 300); #expect(car.fundBalance == 0) }
    }
    /// A bill that was paid becomes a fund. Undoing what it was assigned, then assigning it again, puts that in the fund once.
    @Test(arguments: [150.0, 271], [false, true]) func undoingWhatAFundPaidAsABill(paid: Double, again: Bool) throws {
        line("Rent", 1000, .fixed); line("Food", 500); let car = line("Car", 200, .fund), new = line("New", 197, .fixed); net(1897, 1); net(1971, 0)
        for (name, amount, months) in [("Rent", 1000.0, -1), ("Food", 500, -1), ("New", 197, -1), ("New", paid, 0)] { context.insert(Transaction(title: name, amount: amount, date: month(months), category: name, ledgerScope: "personal")) }
        let batch = UUID()
        func assign(_ parts: [(Double, String, String)]) { for (amount, target, kind) in parts { context.insert(NetAllocation(batchID: batch, date: .now, monthStart: month(0), target: target, kind: kind, amount: amount)); if kind == "fund" { (target == "Car" ? car : new).fundBalance += amount } } }
        assign([(1000, "Rent", "planned"), (500, NetAllocator.flexibleName, "flexible"), (197, "New", "planned"), (200, "Car", "fund")]); try context.save()
        BudgetEditor.edit(in: context) { new.isFund = true; new.fundBalance = 0; BudgetEditor.kindChanged(new, from: .fixed, in: context); BudgetEditor.balanceTyped(new, was: nil, in: context) }
        BudgetEditor.undo(try all(NetAllocation.self), in: context); #expect(new.fundBalance == 0 && car.fundBalance == 0)
        let here = try left(); if again { assign([(1000, "Rent", "planned"), (here - 1397, NetAllocator.flexibleName, "flexible"), (197, "New", "fund"), (200, "Car", "fund")]) }
        // The rest of the month goes by the plan. What's there next month is the cash, in one place each.
        for (name, amount) in [("Rent", 1000.0), ("Food", 300)] { context.insert(Transaction(title: name, amount: amount, date: .now, category: name, ledgerScope: "personal")) }
        try context.save(); let next = NetAssignment.carry(in: context, now: month(1))
        let total = next.money + next.unspent + next.held.values.reduce(0, +), cash = 1897.0 - 1697 + 1971 - paid - 1300
        #expect(abs(total - cash) < 0.02, "\(total) of \(cash)"); if again { #expect(next.held["New"] == 197) }
    }
    /// Two funds whose balances were typed at different times become one: what's in it is what both really had, however old the purchases are.
    @Test(arguments: [true, false], [true, false]) func mergingFundsTypedAtDifferentTimes(typedOff: Bool, otherTyped: Bool) throws {
        line("Rent", 1000, .fixed); let car = line("Car", 0, .fund, balance: 1500), trip = line("Trip", 0, .fund, balance: 500); net(1000, 1); net(1000, 0); buy(1000, "Rent", 1)
        if otherTyped { trip.fundBalanceDate = month(-6) } else { car.fundBalanceDate = month(-6) }
        for back in 1...3 { buy(200, "Car", back) }; buy(60, "Trip", 1); buy(120, "Car", 2, day: 7); buy(-120, "Car", 2, day: 9)
        // (Typed off now: the balances are the person's, whatever was bought since they last typed one.)
        if typedOff { let was = car.fundBalance; car.fundBalance = 900; BudgetEditor.balanceTyped(car, was: was, in: context) }
        let before = total(try carried()), leftBefore = try left()
        BudgetEditor.delete(car, movingTo: trip, in: context); try context.save()
        #expect(total(try carried()) == before); #expect(try left() == leftBefore); if typedOff { #expect(trip.fundBalance == 1340) }
        // The next purchase, typed off the balance shown, is the only thing that changes.
        let shown = trip.fundBalance; context.insert(Transaction(title: "Trip", amount: 50, date: .now, category: "Trip", ledgerScope: "personal"))
        if typedOff { BudgetEditor.edit(in: context) { trip.fundBalance = shown - 50; BudgetEditor.balanceTyped(trip, was: shown, in: context) } }
        try context.save(); #expect(abs(total(NetAssignment.carry(in: context, now: month(1))) - (before - 50)) < 0.02)
    }
    /// What a fund couldn't pay in earlier months came from Net then. It doesn't use up what was put in the fund this month.
    @Test(arguments: [0.0, 90]) func mergingAFundThatWasShortBefore(refund: Double) throws {
        line("Rent", 1000, .fixed); let car = line("Car", 0, .fund, balance: 700), trip = line("Trip", 300, .fund, balance: 400); car.fundBalanceDate = Calendar.books.endOfDay(for: .now)
        net(2500, 1); net(2500, 0); buy(1000, "Rent", 1); buy(500, "Trip", 1)
        context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: "Trip", kind: "fund", amount: 300))
        context.insert(Transaction(title: "Trip", amount: 450, date: .now, category: "Trip", ledgerScope: "personal"))
        if refund > 0 { context.insert(Transaction(title: "Trip", amount: -refund, date: .now, category: "Trip", ledgerScope: "personal")) }
        try context.save(); let before = total(try carried()), leftBefore = try left(), next = NetAssignment.carry(in: context, now: month(1))
        BudgetEditor.delete(trip, movingTo: car, in: context); try context.save()
        #expect(abs(total(try carried()) - before) < 0.02)
        // (The bigger fund may pay for more of what was bought: then that much more is left to assign, and that much less in the fund.)
        let after = NetAssignment.carry(in: context, now: month(1)); #expect(abs(total(after) - total(next)) < 0.02); #expect(after.money >= next.money)
        #expect(abs((try left() - after.money) - (leftBefore - next.money)) < 0.02)
    }
    /// Money assigned to a fund nobody typed a balance for may turn out to be spent on something else, also when a typed one was put with it.
    @Test(arguments: [true, false]) func mergingDoesntVouchForAFundNobodyTyped(intoTyped: Bool) throws {
        line("Rent", 1000, .fixed); line("Food", 500); let car = line("Car", 200, .fund, balance: 200), trip = line("Trip", 100, .fund, balance: 100); net(1800, 0)
        for (target, kind, amount) in [("Rent", "planned", 1000.0), (NetAllocator.flexibleName, "flexible", 500), ("Car", "fund", 200), ("Trip", "fund", 100)] { context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: target, kind: kind, amount: amount)) }
        func bought(_ amount: Double, _ name: String) { context.insert(Transaction(title: name, amount: amount, date: .now, category: name, ledgerScope: "personal")) }
        bought(150, "Car"); BudgetEditor.edit(in: context) { car.fundBalance = 50; BudgetEditor.balanceTyped(car, was: 200, in: context) }
        bought(1000, "Rent"); bought(554, "Food"); try context.save()
        #expect(abs(total(NetAssignment.carry(in: context, now: month(1))) - 96) < 0.02)
        BudgetEditor.delete(intoTyped ? trip : car, movingTo: intoTyped ? car : trip, in: context); try context.save()
        #expect((intoTyped ? car : trip).fundBalance == 150); #expect(abs(total(NetAssignment.carry(in: context, now: month(1))) - 96) < 0.02)
        // A balance typed after that is the person's word again.
        let left = intoTyped ? car : trip; BudgetEditor.edit(in: context) { left.fundBalance = 140; BudgetEditor.balanceTyped(left, was: 150, in: context) }
        #expect(!FundBalance.isPartlyTyped(left.fundBalanceDate)); #expect(abs(total(NetAssignment.carry(in: context, now: month(1))) - 140) < 0.02)
    }
    /// A refund this month of what one of the funds bought before is in the balance of the two, once: next month too.
    @Test func mergingAfterARefund() throws {
        line("Rent", 1000, .fixed); let car = line("Car", 200, .fund, balance: 200), gym = line("Gym", 100, .fund, balance: 50); gym.fundBalanceDate = month(0); net(1200, 1); net(1000, 0)
        context.insert(Transaction(title: "Tires", amount: 200, date: month(-1).addingTimeInterval(86400 * 10), category: "Car", ledgerScope: "personal"))
        context.insert(Transaction(title: "Tires", amount: -200, date: .now, category: "Car", ledgerScope: "personal")); try context.save()
        let next = total(NetAssignment.carry(in: context, now: month(1)))
        BudgetEditor.delete(car, movingTo: gym, in: context); try context.save()
        let after = total(NetAssignment.carry(in: context, now: month(1))); #expect(abs(after - next) < 0.02, "\(after) not \(next)")
    }
    private func now(_ amount: Double, _ name: String) { context.insert(Transaction(title: "Tires", amount: amount, date: .now, category: name, ledgerScope: "personal")) }
    /// This month's Net is assigned: the plan's amount is in the fund.
    private func assigned(_ fund: BudgetCategory) { context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: fund.name, kind: "fund", amount: fund.monthlyLimit)); fund.fundBalance += fund.monthlyLimit }
    private func nextMonth() throws -> Double { try context.save(); return total(NetAssignment.carry(in: context, now: month(1))) }
    /// As the forms do it: `moved` of it came from this month's Net.
    private func type(_ balance: Double, _ fund: BudgetCategory, moved: Double = 0) throws {
        let was = fund.fundBalance, here = try left()
        BudgetEditor.edit(in: context) { fund.fundBalance = balance; let moved = moved > 0 ? BudgetEditor.recordMoved(moved, to: fund.name, left: here, in: context) : 0; BudgetEditor.balanceTyped(fund, was: was, moved: moved, in: context) }
        try context.save()
    }
    /// Bought and brought back before the balance was typed again: raising it then puts in what it's raised by, not the refund.
    @Test(arguments: [30.0, 200, 300], [true, false]) func raisingAFundAfterAReturn(by amount: Double, fromNet: Bool) throws {
        line("Rent", 1000, .fixed); let car = line("Car", 200, .fund, balance: 300); car.fundBalanceDate = month(-1); net(2400, 0); assigned(car)
        now(200, "Car"); now(-200, "Car"); let before = try nextMonth(), start = try left()
        try type(500 + amount, car, moved: fromNet ? amount : 0)
        #expect(try left() == start - (fromNet ? amount : 0)); let after = try nextMonth(); #expect(abs(after - before - (fromNet ? 0 : amount)) < 0.02, "\(after) not \(before)")
    }
    /// The first balance ever typed for a fund is what the months say it has: a return in an earlier month isn't taken off what's left.
    @Test func theFirstBalanceTypedAfterAReturn() throws {
        line("Rent", 1000, .fixed); let car = line("Car", 200, .fund); for back in 0...3 { net(1300, back); if back > 0 { buy(1000, "Rent", back); give(200, car, back) } }; assigned(car)
        buy(200, "Car", 2).title = "Tires"; buy(-200, "Car", 1).title = "Tires"
        now(127, "Car"); let has = try #require(try carried().held["Car"]), start = try left(), before = try nextMonth(); #expect(has == 600)
        try type(has + 200 - 127, car); #expect(try left() == start); let after = try nextMonth(); #expect(abs(after - before) < 0.02, "\(after) not \(before)")
    }
    /// Net put in a fund that had nothing left is only there from then on: it didn't pay for what was bought before.
    @Test(arguments: [50.0, 150], [true, false]) func raisingAnEmptyFundFromNet(by amount: Double, typedBefore: Bool) throws {
        line("Rent", 1000, .fixed); let car = line("Car", 0, .fund); if typedBefore { car.fundBalanceDate = month(-1) }; net(2400, 0)
        now(100, "Car"); let start = try left(), before = try nextMonth(); try type(amount, car, moved: amount); #expect(try left() == start - amount)
        let next = NetAssignment.carry(in: context, now: month(1)); #expect(abs(total(next) - before) < 0.02); #expect(abs((next.held["Car"] ?? 0) - amount) < 0.02)
    }
    /// Its balance shows nothing, but the plan had put something in it, so it did pay for what was bought: nothing's lost when it's raised.
    @Test(arguments: [100.0, 200, 250], [1, 2]) func raisingAFundWhosePlanPaid(bought: Double, months: Int) throws {
        line("Rent", 1000, .fixed); let car = line("Car", 100, .fund); for back in 1...months { net(1400, back); buy(1000, "Rent", back) }; net(1400, 0)
        now(bought, "Car"); let start = try left(), before = try nextMonth(); try type(80, car, moved: 80); let after = try left()
        // What's left of this month's plan isn't counted once a balance is typed, until its Net is assigned (README).
        #expect(after <= start - 80 && after >= start - 180); let next = try nextMonth(); #expect(next <= before + 0.02 && next >= before - 20.02, "\(next) not \(before)")
    }
    /// As the forms do it, on a day last month.
    private func typed(_ balance: Double, _ fund: BudgetCategory, moved: Double = 0, on: Date) throws {
        let was = fund.fundBalance, here = NetAssignment.leftToAssign(in: context, now: on)
        BudgetEditor.edit(in: context, now: on) {
            fund.fundBalance = balance; let put = moved > 0 ? BudgetEditor.recordMoved(moved, to: fund.name, left: here, in: context, now: on) : 0
            BudgetEditor.balanceTyped(fund, was: was, moved: put, in: context, now: on)
        }
        try context.save()
    }
    /// Lowered to nothing after a purchase, and days later more is bought from it: what it had is gone, so what's moved in then all comes out of Net.
    @Test(arguments: [40.0, 60, 130], [(0.0, 100.0), (100, 100), (100, 0)]) func raisingAFundThatWasSpentToNothing(more: Double, _ had: (plan: Double, moved: Double)) throws {
        line("Rent", 1000, .fixed); let car = line("Car", had.plan, .fund); net(1900, 1); buy(1000, "Rent", 1); try context.save()
        if had.moved > 0 { try typed(had.moved, car, moved: had.moved, on: day(2, 1)) } else { context.insert(NetAllocation(batchID: UUID(), date: day(2, 1), monthStart: month(-1), target: "Car", kind: "fund", amount: had.plan)); car.fundBalance = had.plan; try context.save() }
        buy(100, "Car", on: day(5, 1)); try typed(0, car, on: day(5, 1)); buy(more, "Car", on: day(8, 1)); try context.save()
        func left() -> Double { NetAssignment.leftToAssign(in: context, now: day(10, 1)) }
        let start = left(), before = total(NetAssignment.carry(in: context, now: month(0))); try typed(50, car, moved: 50, on: day(10, 1)); #expect(left() <= start - 50 + 0.02, "\(left()) from \(start)")
        let next = NetAssignment.carry(in: context, now: month(0)); #expect(abs(total(next) - before) < 0.02, "\(total(next)) not \(before)"); #expect((next.held["Car"] ?? 0) > 50 - 0.02)
    }
    /// Part of last month's purchase is brought back, and then it's raised from Net a few times: the refund is there once.
    @Test(arguments: [false, true]) func raisingAnEmptyLookingFundAfterAPartReturn(raisedFirst: Bool) throws {
        line("Rent", 1000, .fixed); let car = line("Car", 50, .fund); for back in [2, 1] { net(1900, back); buy(1000, "Rent", back) }; buy(60, "Car", on: day(12, 2)); try context.save()
        func raise(_ on: Date) throws { try typed(car.fundBalance + NetAssignment.unshown("Car", in: context, now: on) + 50, car, moved: 50, on: on) }
        if raisedFirst { try raise(day(5, 1)) }; buy(-30, "Car", on: day(8, 1)); try context.save()
        // Nothing in all but 3,800 of Net, less both months' rent and what the fund was used for.
        for times in 1...3 { try raise(day(8 + 3 * Double(times), 1)); let all = total(NetAssignment.carry(in: context, now: month(0))); #expect(all <= 1770.02, "\(all)") }
    }
    /// Two phones rename a fund differently before they sync, or one renames it and the other puts it in another fund. Its money is there once.
    @Test(arguments: [(false, false), (true, false), (true, true)], [false, true]) func changedDifferentlyOnTwoPhones(_ other: (deleted: Bool, theirs: Bool), twice: Bool) throws {
        let (deleted, theirs) = other
        line("Rent", 1000, .fixed); let trip = line("Trip", 100, .fund), car = line("Car", 50, .fund); for back in [2, 1] { net(1250, back); buy(1000, "Rent", back); give(100, trip, back); give(50, car, back) }; net(1200, 0); try context.save()
        let start = try left(); if twice { BudgetEditor.rename(trip, to: "Travle", in: context) }; BudgetEditor.rename(trip, to: "Travel", in: context); try context.save(); #expect(try left() == start)
        let other = LineChange(kind: .line, from: "Trip", to: deleted ? "Car" : "Holiday", removed: deleted); other.changedAt = .now.addingTimeInterval(60); context.insert(other)
        if deleted { car.fundBalance += trip.fundBalance; context.delete(trip) } else { trip.name = "Holiday" }
        if theirs { for allocation in try all(NetAllocation.self) where allocation.target == "Travel" { allocation.target = "Car" } }; try context.save()
        _ = BudgetEditor.tidy(lines: try all(BudgetCategory.self), goals: [], transactions: try all(Transaction.self), changes: try all(LineChange.self), in: context); try context.save()
        #expect(try left() == start); let carry = try carried(); #expect(abs(carry.held.values.reduce(0, +) - 300) < 0.02, "\(carry.held)")
    }
    /// Bought last month, brought back this month, and then the fund is put in another one, whose balance knew of last month's purchases: the refund is there once.
    @Test func mergingAfterAReturnCountsItOnce() throws {
        line("Rent", 1000, .fixed); line("Food", 500); let gifts = line("Gifts", 100, .fund, balance: 300), home = line("Home", 200, .fund, balance: 300); net(1800, 1); give(100, gifts, 1); give(200, home, 1)
        gifts.fundBalanceDate = day(3, 1); buy(120, "Gifts", on: day(9, 1)); buy(50, "Home", on: day(11, 1)); home.fundBalance = 450; try context.save(); BudgetEditor.balanceTyped(home, was: 500, in: context, now: day(11, 1)); buy(1000, "Rent", 1); buy(500, "Food", 1)
        net(2000, 0); assigned(gifts); assigned(home); context.insert(Transaction(title: "Tires", amount: -120, date: .now, category: "Gifts", ledgerScope: "personal")); try context.save()
        let before = total(try carried()), start = try left(), next = try nextMonth(); BudgetEditor.delete(gifts, movingTo: home, in: context)
        #expect(home.fundBalance == 1150); let after = total(try carried()); #expect(abs(after - before) < 0.02, "\(after) not \(before)"); #expect(abs(try nextMonth() - next) < 0.02); #expect(try left() == start)
        try type(1250, home, moved: 100); #expect(try left() == start - 100)
    }
    /// Part of what was bought last month is brought back, and the balance raised a few times before anyone types either in it: each adds what it's raised by.
    @Test func raisingAFundAgainAndAgainAfterAPartReturn() throws {
        line("Rent", 1000, .fixed); let car = line("Car", 200, .fund, balance: 300); car.fundBalanceDate = month(-2); net(1200, 1); buy(1000, "Rent", 1); give(200, car, 1); net(1200, 0); assigned(car)
        buy(200, "Car", on: day(5, 1)); now(-50, "Car"); let before = try nextMonth()
        for times in 1...3 { try type(car.fundBalance + 30, car); let after = try nextMonth(); #expect(abs(after - before - 30 * Double(times)) < 0.02, "\(after) not \(before + 30 * Double(times))") }
    }
    /// The plan was edited, money was taken out by hand, something the balance shows was bought is brought back, and then all of it is spent: the refund went with it.
    @Test func spendingAReturnThatWasInTheBalance() throws {
        line("Rent", 1000, .fixed); let food = line("Food", 100), car = line("Car", 0, .fund, balance: 3000); for back in [2, 1] { net(1100, back); buy(1000, "Rent", back); buy(100, "Food", back) }; try context.save()
        BudgetEditor.edit(in: context, now: day(3, 1)) { BudgetEditor.keepPast(of: food); food.monthlyLimit = 99 }
        func typed(_ balance: Double, _ on: Date) { let was = car.fundBalance; car.fundBalance = balance; BudgetEditor.balanceTyped(car, was: was, in: context, now: on) }
        typed(2000, day(4, 1)); buy(700, "Car", on: day(9, 1)); try context.save(); typed(1300, day(9, 1)); buy(-700, "Car", on: day(12, 1)); buy(2000, "Car", on: day(14, 1))
        let held = try carried().held["Car"] ?? 0; #expect(abs(held) < 0.02, "\(held)")
    }
    private func day(_ day: Double, _ back: Int = 0) -> Date { month(-back).addingTimeInterval(day * 86_400 + 43_200) }
    private func buy(_ amount: Double, _ name: String, on date: Date) { context.insert(Transaction(title: "Tires", amount: amount, date: date, category: name, ledgerScope: "personal")) }
    /// What a fund that was put in another had bought comes back, and then all of it is spent: the fund paid with the refund, too.
    @Test func aReturnOfWhatAMergedFundBought() throws {
        line("Rent", 1000, .fixed); let car = line("Car", 200, .fund, balance: 100), trip = line("Trip", 100, .fund, balance: 150)
        for back in [3, 2, 1] { net(1700, back); buy(1000, "Rent", back); give(200, car, back); give(100, trip, back) }; net(1700, 0); assigned(car); assigned(trip)
        buy(60, "Trip", on: day(9, 2)); try context.save(); BudgetEditor.delete(trip, movingTo: car, in: context); let start = try left(), before = try nextMonth(), all = car.fundBalance
        now(-60, "Car"); now(all, "Car"); #expect(try left() == start); try type(0, car)
        let after = try nextMonth(); #expect(abs(after - before - 60 + all) < 0.02, "\(after) not \(before + 60 - all)"); #expect(try left() == start)
    }
    /// A balance typed with a return in it, for a purchase it had come down for: the fund has all of that, this month as well as next.
    @Test func aBalanceTypedWithAReturnInIt() throws {
        line("Rent", 1000, .fixed); let car = line("Car", 200, .fund, balance: 300); car.fundBalanceDate = month(-3); net(1200, 2); buy(1000, "Rent", 2); give(200, car, 2); buy(100, "Car", on: day(10, 2)); try context.save()
        car.fundBalance = 400; BudgetEditor.balanceTyped(car, was: 500, in: context, now: day(10, 2))
        net(1200, 1); buy(1000, "Rent", 1); give(200, car, 1); net(1200, 0); assigned(car); buy(-100, "Car", on: day(9)); try context.save()
        func held() throws -> Double { try context.save(); return total(NetAssignment.carry(in: context, now: day(9))) }
        let before = try held(), next = try nextMonth(); BudgetEditor.edit(in: context, now: day(9)) { car.fundBalance = 900; BudgetEditor.balanceTyped(car, was: 800, in: context, now: day(9)) }
        let after = try held(); #expect(abs(after - before) < 0.02, "\(after) not \(before)"); #expect(abs(try nextMonth() - next) < 0.02)
    }
    /// The same with a bill: what the goal has isn't Safe to Spend once the bill is paid, and doesn't count as put toward the bill.
    @Test func aGoalsMoneyIsntForTheBillItsFundBecame() throws {
        let car = line("Car", 200, .fund); line("Rent", 1000, .fixed); line("Food", 500); net(1700, 0)
        let goal = SavingsGoal(name: "Car", target: 5000, targetDate: month(9)); context.insert(goal)
        for (amount, target, kind) in [(1000.0, "Rent", "planned"), (500, NetAllocator.flexibleName, "flexible"), (200, "Car", "fund")] { context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: target, kind: kind, amount: amount)) }
        car.fundBalance = 700; goal.saved = 700; func toward() throws -> Double { NetAssignment.towardPlan(try all(NetAllocation.self), categories: try all(BudgetCategory.self), taxLineName: "Tax reserve")["Car"] ?? 0 }
        #expect(try toward() == 200); change(car, to: .fixed); #expect(try toward() == 0); #expect(goal.saved == 700)
        context.insert(Transaction(title: "Car", amount: 200, date: .now, category: "Car", ledgerScope: "personal")); try context.save()
        // $1,700 came in: $200 is in the goal, $200 paid the bill and $1,000 is for rent.
        #expect(try #require(NetAssignment.funding(entries: try all(Transaction.self).ledgerEntries, categories: try all(BudgetCategory.self), allocations: try all(NetAllocation.self), taxPayments: [], settings: nil, now: .now)).limit == 300)
    }
    /// A goal of the fund's name keeps its money when the line becomes an everyday one: Safe to Spend doesn't count it.
    @Test func aGoalsMoneyIsntSafeToSpendOnceItsFundIsEveryday() throws {
        let car = line("Car", 200, .fund); line("Rent", 1000, .fixed); line("Food", 700); net(2400, 0)
        let goal = SavingsGoal(name: "Car", target: 5000, targetDate: month(9)); context.insert(goal)
        for (amount, target, kind) in [(1000.0, "Rent", "planned"), (700, NetAllocator.flexibleName, "flexible"), (200, "Car", "fund"), (500, "Car", "extra")] { context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: target, kind: kind, amount: amount)) }
        car.fundBalance = 700; goal.saved = 700; #expect(try left() == 0)
        func here() throws -> Double { try context.save(); return try #require(NetAssignment.funding(entries: try all(Transaction.self).ledgerEntries, categories: try all(BudgetCategory.self), allocations: try all(NetAllocation.self), taxPayments: [], settings: nil, now: .now)).limit }
        let before = try here(); change(car, to: .everyday); #expect(try here() == before); #expect(try left() == 0)
    }
    /// Undoing when a goal of the fund's name shares its money, or when neither is there any more.
    @Test func undoingWithAGoalOrNothing() throws {
        line("Rent", 1000, .fixed); net(2000, 0); let goal = SavingsGoal(name: "Boat", target: 5000, targetDate: month(9)); goal.saved = 300; context.insert(goal)
        func extra(_ name: String) -> NetAllocation { let new = NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: name, kind: "extra", amount: 200); context.insert(new); return new }
        let whole = try left(), one = extra("Boat"); #expect(BudgetEditor.undo([one], in: context).isEmpty && goal.saved == 100); #expect(try left() == whole)
        let two = extra("Boat"); #expect(BudgetEditor.undo([two], in: context) == ["Boat": 100] && goal.saved == 0); #expect(try left() == whole - 100)
        #expect(BudgetEditor.undo([extra("Nowhere")], in: context).isEmpty); #expect(try left() == whole - 100)
    }
    /// A fund is deleted and its money assigned again, in a month that overspends. Another fund had paid with the plan's money.
    @Test func anEndedFundDoesntHideWhatOthersSpent() throws {
        var state = NetCarry.State(); state.carry.held = ["Car": 800, "Trip": 0]; state.fromNet = ["Car": 800]; state.inPots = 700; state.account = 100
        state.end("Car", .free); #expect(state.carry.money == 800 && state.inPots == 0 && state.account == 800)
    }
    /// The everyday lines share one pot: it covers what the new one was overspent by, so that isn't kept for it twice.
    @Test func anOverspentFundMadeEverydayLeavesWhatThePotCovers() throws {
        let (_, _, trip) = assignedMonth(); buy(284, "Trip", 0, day: 0); change(trip, to: .everyday)
        #expect(try all(NetAllocation.self).filter { $0.target == NetAllocator.flexibleName }.reduce(0) { $0 + $1.amount } == 900); #expect(try left() == 600)
    }
    /// A refund of last month's purchase comes back as money to assign, so it can't also count as less spent on the bill this month.
    @Test func anOldRefundCountsOnce() throws {
        let (rent, _, _) = assignedMonth(); buy(1000, "Rent", 0, day: 0)
        let old = try #require(try all(Transaction.self).filter { $0.category == "Rent" && $0.date < month(0) }.max { $0.date < $1.date }); old.title = "Repair"
        context.insert(Transaction(title: "Repair", amount: -200, date: month(0), category: "Rent", ledgerScope: "personal")); #expect(try left() == 200)
        BudgetEditor.edit(in: context) { BudgetEditor.keepPast(of: rent); rent.monthlyLimit = 700 }; #expect(try left() == 200)
    }

    /// Any run of edits: not a cent appears or goes missing. Money in a fund stays in one, is free to assign, or stays in the goal of its name; what the
    /// everyday lines left stays, and no other fund changes. (Of savings from before the records, none becomes Net to assign that wasn't there.)
    @Test(arguments: 0..<8) func anyRunOfEditsKeepsEveryDollar(part: Int) throws {
        var notes: [String] = []
        for round in 0..<14 where notes.count < 4 {
            for record in try all(BudgetCategory.self) { context.delete(record) }
            for record in try all(Transaction.self) { context.delete(record) }
            for record in try all(NetAllocation.self) { context.delete(record) }
            for record in try all(LineChange.self) { context.delete(record) }
            for record in try all(SavingsGoal.self) { context.delete(record) }
            var r = Rng(s: UInt64(part * 100 + round) &* 0x9E3779B97F4A7C15 &+ 0xFACE | 1)
            func roll(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &r)) }
            func chance(_ p: Int) -> Bool { Int.random(in: 0..<100, using: &r) < p }
            var lines = [line("Rent", 1500, .fixed), line("Food", 800), line("Fun", 300), line("Gym", 100, .fixed), line("Car", 200, .fund), line("Trip", 100, .fund), line("Home", 150, .fund)]
            let given = chance(60), rolls = chance(30), own = chance(35)
            if own { for line in lines where line.isFund && chance(60) { line.fundBalance = roll(50...1500) } }
            if own || chance(20) { context.insert(SavingsGoal(name: "Trip", target: 5000, saved: 300, targetDate: .now)) }
            for back in 1...6 {
                net(roll(2000...4200), back); if chance(30) { net(roll(100...900), back) }
                for line in lines {
                    let most = Int(line.monthlyLimit)
                    if line.isFund { if chance(25) { buy(roll(20...900), line.name, back, day: Int(roll(2...25))) }; if given, chance(70) { give(roll(10...most), line, back) }; if rolls, chance(20) { give(roll(10...100), line, back, "rollover") } }
                    else if chance(90) { buy(roll(most / 3...most * 5 / 4), line.name, back, day: Int(roll(2...25)), split: chance(15) ? [("Food", 1000)] : []) }
                }
                if chance(25) { buy(-roll(5...120), chance(50) ? "Food" : "Car", back, day: 27) }
            }
            var log: [String] = [], before = try carried(), names = 0
            for _ in 0..<7 {
                // Between edits: something recorded late, or a balance typed.
                if chance(25), let line = lines.randomElement(using: &r) { buy(roll(10...300), line.name, Int(roll(1...5)), day: Int(roll(2...25))); log.append("late \(line.name)"); before = try carried() }
                if own, chance(25), let fund = lines.filter(\.isFund).randomElement(using: &r) { let held = fund.fundBalance; fund.fundBalance = roll(0...1500); BudgetEditor.balanceTyped(fund, was: held, in: context); log.append("\(fund.name) typed \(fund.fundBalance)"); before = try carried() }
                let index = Int.random(in: 0..<lines.count, using: &r), line = lines[index], other = lines[(index + 1 + Int.random(in: 0..<(lines.count - 1), using: &r)) % lines.count]
                let kind = LineKind.allCases[Int.random(in: 0..<3, using: &r)], heldBefore = before.held[line.name] ?? 0, name = line.name, wasFund = line.isFund, goal = try all(SavingsGoal.self).contains { $0.name == name }; var freed = 0.0, moves: String?
                switch Int.random(in: 0..<10, using: &r) {
                case 0...2 where lines.count > 3:
                    let to = chance(70) ? other : nil; log.append("delete \(name) (\(line.kind)) into \(to.map { "\($0.name) (\($0.kind))" } ?? "nothing")")
                    if wasFund { if goal { moves = "" } else if let to, to.isFund { moves = to.name } else { freed = heldBefore } }
                    BudgetEditor.delete(line, movingTo: to, in: context); lines.remove(at: index)
                case 3...5: log.append("\(name) from \(line.kind) to \(kind)"); if wasFund, kind != .fund { if goal { moves = "" } else { freed = heldBefore } }; change(line, to: kind, balance: line.fundBalance)
                case 6: names += 1; log.append("rename \(name) to New \(names)"); BudgetEditor.rename(line, to: "New \(names)", in: context); moves = wasFund ? line.name : nil
                case 7: let old = ["Rent", "Food", "Car", "Trip", "Gym"].first { gone in !lines.contains { $0.name == gone } } ?? "Extra \(names)"; names += 1; log.append("add \(old) as \(kind)"); lines.append(add(old, roll(10...300), kind))
                default: let limit = roll(0...900); log.append("\(name) at \(limit)"); BudgetEditor.edit(in: context) { BudgetEditor.keepPast(of: line); line.monthlyLimit = limit }
                }
                let after = try carried()
                var expected = before.held.filter { $0.value > 0.005 }
                if freed > 0 || moves != nil { expected[name] = nil }
                if let moves, !moves.isEmpty, heldBefore > 0.005 { expected[moves, default: 0] += heldBefore }
                let same = Set(expected.keys).union(after.held.keys).allSatisfy { abs((expected[$0] ?? 0) - (after.held[$0] ?? 0)) < 0.02 }
                // (With a goal of its name, what only the plan put in it: `aFundsMoneyIsNeverLost`.)
                let back = after.money - before.money, right = moves == "" ? back > -0.02 && back < heldBefore + 0.02 : own ? back > -0.02 && back < freed + 0.02 : abs(back - freed) < 0.02
                if !right || abs(after.unspent - before.unspent) > 0.02 || !same {
                    notes.append("part \(part) round \(round): \(log.joined(separator: "; ")): \(before.money) \(before.unspent) \(before.held.filter { $0.value > 0 }) became \(after.money) \(after.unspent) \(after.held.filter { $0.value > 0 })"); break
                }
                before = after
            }
        }
        #expect(notes.isEmpty, "\(notes.joined(separator: "\n"))")
    }
}
