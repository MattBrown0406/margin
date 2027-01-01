import Foundation
import Testing
@testable import MarginLogic

private func zone(_ id: String) -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: id)!; c.firstWeekday = 1; return c }
private let utc = zone("UTC")
private let us = Locale(identifier: "en_US")
private func d(_ y: Int, _ m: Int, _ day: Int, _ h: Int = 12, _ min: Int = 0, in calendar: Calendar = utc) -> Date { calendar.date(from: DateComponents(year: y, month: m, day: day, hour: h, minute: min))! }
private func spend(_ amount: Double, _ category: String, _ date: Date, scope: String = "personal", title: String = "", job: UUID? = nil) -> LedgerEntry {
    LedgerEntry(date: date, amount: amount, category: category, isIncome: false, ledgerScope: scope, jobID: job, title: title)
}

@Suite struct SplitTests {
    private func stored(_ parts: [(String, Int)], scope: String = "personal") -> String? { PurchaseSplit.encode(parts.map { SplitPart(category: $0.0, cents: $0.1) }, scope: scope) }

    @Test func partsAlwaysAddUpToTheTotalInCents() {
        for total in stride(from: 1.03, through: 400, by: 7.77) {
            let cents = PurchaseSplit.cents(total), a = cents / 3, b = cents / 5
            guard a > 0, b > 0 else { continue }
            let parts = PurchaseSplit.parts(amount: total, category: "Groceries", stored: stored([("Fuel", a), ("Health", b)]), scope: "personal")
            #expect(parts.count == 3)
            #expect(parts.reduce(0) { $0 + $1.cents } == cents)
            #expect(parts[0].category == "Groceries")
        }
    }
    @Test func anOlderVersionsEditKeepsTheTotalRight() {
        let split = stored([("Fuel", 2000), ("Health", 1000)])
        // The amount changed: the entry's own category takes the difference.
        #expect(PurchaseSplit.parts(amount: 80, category: "Groceries", stored: split, scope: "personal").map(\.cents) == [5000, 2000, 1000])
        // Too small to hold the parts any more: the whole of it is in its own category.
        #expect(PurchaseSplit.parts(amount: 30, category: "Groceries", stored: split, scope: "personal") == [SplitPart(category: "Groceries", cents: 3000)])
        // Moved to the business ledger, turned into a refund, or its category set to one of the parts.
        #expect(PurchaseSplit.parts(amount: 80, category: "Travel", stored: split, scope: "business").count == 1)
        #expect(PurchaseSplit.parts(amount: -80, category: "Groceries", stored: split, scope: "personal").count == 1)
        #expect(PurchaseSplit.parts(amount: 80, category: "Fuel", stored: split, scope: "personal") == [SplitPart(category: "Fuel", cents: 7000), SplitPart(category: "Health", cents: 1000)])
    }
    @Test func damagedTextIsNotASplit() {
        for text in ["", "nonsense", "{}", #"{"parts":[{"category":"Fuel","cents":-5}],"scope":"personal"}"#, #"{"parts":[{"category":"","cents":5}],"scope":"personal"}"#,
                     #"{"parts":[{"category":"Fuel","cents":9223372036854775807},{"category":"Health","cents":9223372036854775807}],"scope":"personal"}"#] {
            #expect(PurchaseSplit.parts(amount: 80, category: "Groceries", stored: text, scope: "personal") == [SplitPart(category: "Groceries", cents: 8000)])
        }
        #expect(PurchaseSplit.encode([], scope: "personal") == nil)
    }
    @Test func refundsSplitToo() {
        let parts = PurchaseSplit.parts(amount: -50, category: "Groceries", stored: stored([("Fuel", -1500)]), scope: "personal")
        #expect(parts.map(\.cents) == [-3500, -1500])
    }
    /// Less than half of a bill is a part payment: the rest is still due.
    @Test(arguments: [(200.0, [800.0]), (500, []), (0, [1000])]) func aPartPaymentLeavesTheRestDue(paid: Double, due: [Double]) {
        let now = d(2026, 12, 10), entries = [spend(paid, "Rent", d(2026, 12, 5))]
        let bills = [(name: "Rent", dueDay: 28, amount: 1000.0, paidThisMonth: BillPayments.isPaid(BillPayments.paid("Rent", dueDay: 28, planned: 1000, in: now, entries: entries, now: now, calendar: utc), planned: 1000))]
        #expect(RecurringDetector.upcoming(recurring: [], bills: bills, entries: entries, now: now, until: d(2026, 12, 30), calendar: utc).map(\.amount) == due)
    }
    /// One line can cover several bills. What it plans for isn't listed again under each of them; only what goes past it is.
    @Test(arguments: [(450.0, 5, [450.0]), (450, 10, [300]), (450, 16, [100]), (200, 5, [200, 80, 50]), (1000, 5, [1000])]) func aLineThatCoversSeveralBills(planned: Double, day: Int, due: [Double]) {
        let now = d(2026, 12, day), all = [("Power", 150.0, 8), ("Water", 80, 15), ("Gas", 100, 20)]
        let entries = (8...12).flatMap { month in all.map { spend($0.1, "Utilities", d(2026, month, $0.2), title: $0.0) } }.filter { $0.date <= now }
        let recurring = RecurringDetector.detect(entries: entries, now: now, calendar: utc); #expect(recurring.count == 3)
        let paid = BillPayments.isPaid(BillPayments.paid("Utilities", dueDay: 12, planned: planned, in: now, entries: entries, now: now, calendar: utc), planned: planned)
        let listed = RecurringDetector.upcoming(recurring: recurring, bills: [(name: "Utilities", dueDay: 12, amount: planned, paidThisMonth: paid)], entries: entries, now: now, until: d(2026, 12, 31), calendar: utc)
        #expect(listed.map(\.amount) == due, "\(listed)")
    }
    /// Rent that posts a few days before it's due, for a little less or more than planned, is that month's rent every time.
    @Test(arguments: [900.0, 950, 1000, 1050]) func aBillPaidALittleEarlyEachMonth(paid: Double) {
        let now = d(2026, 12, 27), entries = (8...11).map { spend(paid, "Rent", d(2026, $0, 28), title: "Acme Property") }
        let listed = RecurringDetector.upcoming(recurring: RecurringDetector.detect(entries: entries, now: now, calendar: utc), bills: [(name: "Rent", dueDay: 5, amount: 1000, paidThisMonth: true)], entries: entries, now: now, until: d(2027, 2, 7), calendar: utc)
        #expect(listed.map(\.amount) == [1000, 1000], "\(listed)")
    }
    @Test func everyCategoryTotalHonorsTheSplit() {
        let day = d(2026, 12, 10), whole = spend(100, "Groceries", day, title: "Costco")
        let entries = whole.split(stored([("Mortgage", 4000)]))
        let lines = [PlanLine(name: "Groceries", monthlyLimit: 500, isFlexible: true), PlanLine(name: "Mortgage", monthlyLimit: 40, isFlexible: false, dueDay: 12)]
        #expect(entries.map(\.amount) == [60, 40])
        #expect(entries.personalSpendingThisMonth(through: day, calendar: utc) == ["Groceries": 60, "Mortgage": 40])
        #expect(SafeToSpend.compute(entries: entries, lines: lines, now: d(2026, 12, 11), calendar: utc).flexibleLeft == 440)
        let widget = WidgetSnapshot(entries: entries, lines: lines, now: d(2026, 12, 11), calendar: utc)
        #expect(widget.spentBeforeToday == 60)
        #expect(BillPayments.paid("Mortgage", dueDay: 12, planned: 40, in: day, entries: entries, now: d(2026, 12, 11), calendar: utc) == 40)
        // Business: a hotel bill with meals on it.
        let hotel = spend(300, "Lodging", day, scope: "business").split(stored([("Meals", 8000)], scope: "business"))
        let report = ScheduleC.report(entries: hotel, year: 2026, calendar: utc)
        #expect(report.lines.map(\.line) == ["24a", "24b"])
        #expect(report.lines.map(\.amount) == [220, 40])
    }
    @Test func aSplitSubscriptionIsStillOneChargePerCycle() {
        let entries = (0..<4).flatMap { spend(30, "Groceries", d(2026, 9 + $0, 5), title: "Costco delivery").split(stored([("Health", 1000)])) }
        let found = RecurringDetector.detect(entries: entries, now: d(2026, 12, 20), calendar: utc)
        #expect(found.count == 1)
        #expect(found.first?.typicalAmount == 30)
        #expect(found.first?.category == "Groceries")
    }
    @Test func renamingFollowsIntoPersonalSplitsOnly() {
        let personal = stored([("Fuel", 2000), ("Travel", 500)]), business = stored([("Travel", 500)], scope: "business")
        #expect(PurchaseSplit.categories(PurchaseSplit.renaming(personal, from: "Travel", to: "Trips"), scope: "personal") == ["Fuel", "Trips"])
        #expect(PurchaseSplit.renaming(business, from: "Travel", to: "Trips") == business)
        #expect(PurchaseSplit.renaming(nil, from: "Travel", to: "Trips") == nil)
        #expect(PurchaseSplit.renaming(personal, from: "Rent", to: "Trips") == personal)
    }
    @Test func theFormAddsUpOrSaysWhy() {
        var draft = SplitDraft(rows: [.init(category: "Fuel", amount: "20.10"), .init(category: "Health", amount: "")])
        #expect(draft.problem(total: 60, main: "Groceries", locale: us) == .amountMissing)
        #expect(draft.rest(total: 60, locale: us) == 39.90)
        draft.rows[1].amount = "39.90"
        #expect(draft.problem(total: 60, main: "Groceries", locale: us) == .tooMuch)
        draft.rows[1].amount = "9.95"
        #expect(draft.problem(total: 60, main: "Groceries", locale: us) == nil)
        #expect(draft.problem(total: 60, main: "Fuel", locale: us) == .sameCategory("Fuel"))
        let saved = draft.stored(scope: "personal", isRefund: false, locale: us)
        #expect(PurchaseSplit.parts(amount: 60, category: "Groceries", stored: saved, scope: "personal").map(\.cents) == [2995, 2010, 995])
        #expect(PurchaseSplit.parts(amount: -60, category: "Groceries", stored: draft.stored(scope: "personal", isRefund: true, locale: us), scope: "personal").map(\.cents) == [-2995, -2010, -995])
        #expect(SplitDraft(parts: PurchaseSplit.parts(amount: 60, category: "Groceries", stored: saved, scope: "personal")).rows.map(\.amount) == ["20.10", "9.95"])
        #expect(SplitDraft().problem(total: 60, main: "Groceries", locale: us) == nil)
        #expect(SplitDraft().stored(scope: "personal", isRefund: false) == nil)
    }
}

@Suite struct BudgetEditingTests {
    private func change(_ from: String, _ to: String?, removed: Bool = false, _ day: Int = 1) -> LineChangeInfo { .init(from: from, to: to, removed: removed, at: d(2026, 12, day)) }
    private func copy(_ name: String, _ day: Int, byHand: Bool = false) -> BudgetDuplicates.Copy { .init(id: UUID(), name: name, createdAt: d(2026, 1, day), addedByHand: byHand) }
    private let starters: Set<String> = ["Personal", "Fuel", "Fun money"]

    @Test func namesAreCheckedWhateverTheirCaseAndSpacing() {
        #expect(BudgetNames.problem("  ", others: []) == .empty)
        #expect(BudgetNames.problem(" fun   MONEY ", others: ["Fun money"]) == .duplicate("Fun money"))
        #expect(BudgetNames.problem("everyday Spending", others: []) == .reserved)
        #expect(BudgetNames.problem(String(repeating: "a", count: 41), others: []) == .tooLong)
        #expect(BudgetNames.problem("Kids’ camp", others: ["Kids"]) == nil)
        #expect(BudgetNames.clean(" Kids \n camp ") == "Kids camp")
    }
    @Test func anOldNameLeadsThroughEveryChange() {
        let history = LineHistory([change("Fuel", "Gas"), change("Gas", "Car", 2), change("Gym", nil, removed: true), change("Snacks", "Fuel", removed: true)])
        #expect(history.current("fuel") == "Car")
        #expect(history.current("Gym") == nil)
        #expect(history.current("Rent") == "Rent")
        #expect(history.current("Snacks") == "Car")
        #expect(history.current("Snacks", renamesOnly: true) == nil)
        // A loop (two devices renaming opposite ways) ends rather than hanging.
        #expect(LineHistory([change("A", "B"), change("B", "A")]).current("A") != nil)
        // The newest of two changes to one name wins, in either order.
        #expect(LineHistory([change("A", "New", 9), change("a", "Old", 3)]).current("A") == "New")
        #expect(LineHistory([change("a", "Old", 3), change("A", "New", 9)]).current("A") == "New")
        // Two devices renamed Fuel differently; iCloud kept the older rename's name. Both devices' entries find it.
        let conflict = LineHistory([change("Fuel", "Gas", 11), change("Fuel", "Petrol", 10)])
        for name in ["Fuel", "Gas", "gas"] { #expect(conflict.correction(for: name, live: ["Petrol", "Rent"]) == "Petrol") }
        for name in ["Fuel", "Petrol"] { #expect(conflict.correction(for: name, live: ["Gas", "Rent"]) == "Gas") }
        #expect(conflict.correction(for: "Gas", live: ["Fuel", "Rent"]) == nil)            // the renamed line hasn't synced yet: wait
        #expect(LineHistory([change("Fuel", "Gas", 11), change("Fuel", "Petrol", 10), change("Petrol", "Car", 12)]).correction(for: "Gas", live: ["Car"]) == "Car")
        #expect(LineHistory([change("Fuel", "Gas", 1), change("Gas", nil, removed: true, 2)]).correction(for: "Gas", live: ["Rent"]) == nil)     // deleted, name kept
        #expect(conflict.correction(for: "Gym", live: ["Petrol"]) == nil)
        // A name used again: what was renamed before it was is somewhere else, and what was renamed to it since is here.
        let reused = LineHistory([change("Groceries", "Food", 1), change("Food", "Food & home", 2), change("Dining", "Food", 3)]), lines: Set = ["Food", "Food & home"]
        #expect(reused.correction(for: "Groceries", live: lines) == "Food & home"); #expect(reused.correction(for: "Dining", live: lines) == "Food")
        #expect(LineHistory([LineChangeInfo(kind: .goal, from: "Trip", to: "Rome", at: d(2026, 1, 1))]).isEmpty)
    }
    @Test func lateEntriesFindTheirLine() {
        let history = LineHistory([change("Fuel", "Gas"), change("Gym", nil, removed: true), change("Snacks", "Groceries", removed: true)])
        #expect(history.correction(for: "Fuel", live: ["Gas", "Groceries"]) == "Gas")
        #expect(history.correction(for: "Snacks", live: ["Gas", "Groceries"]) == "Groceries")
        #expect(history.correction(for: "Gym", live: ["Gas"]) == nil)            // kept under its own name on purpose
        #expect(history.correction(for: "Fuel", live: ["Fuel", "Gas"]) == nil)    // that line exists
        #expect(history.correction(for: "Fuel", live: ["Groceries"]) == nil)      // the renamed line isn't here yet
        #expect(history.correction(for: "Old thing", live: ["Gas"]) == nil)
    }
    @Test func aRenamedOrDeletedStarterLineDoesNotComeBack() {
        let history = LineHistory([change("Personal", "Me"), change("Fun money", nil, removed: true)])
        let kept = copy("Me", 5), late = copy("Personal", 1), fun = copy("Fun money", 1), fuel = copy("Fuel", 1)
        // The second device's copy is older than the renamed line, and still the renamed one is kept.
        #expect(BudgetDuplicates.toDelete([kept, late, fun, fuel], history: history, starterNames: starters) == [late.id, fun.id])
        #expect(BudgetDuplicates.toDelete([fuel, fun, late, kept], history: history, starterNames: starters) == [late.id, fun.id])
        // The change arrived before the line's new name did: this is the line itself, so it stays.
        #expect(BudgetDuplicates.toDelete([late, fuel], history: history, starterNames: starters).isEmpty)
        // A line the person added under that name is theirs.
        #expect(BudgetDuplicates.toDelete([kept, copy("Fun money", 9, byHand: true)], history: history, starterNames: starters).isEmpty)
        // Not a starter name: only a person can have added it.
        // Renamed, then deleted under its new name: a second device's starter copy stays gone, wherever the entries went.
        for destination in [nil, "Personal"] {
            let ended = LineHistory([change("Fuel", "Gas"), change("Gas", destination, removed: true)])
            #expect(ended.endsDeleted("fuel") && BudgetDuplicates.toDelete([fuel], history: ended, starterNames: starters) == [fuel.id])
        }
        #expect(BudgetDuplicates.toDelete([copy("Debt payments", 3)], history: LineHistory([change("Debt payments", nil, removed: true)]), starterNames: starters).isEmpty)
    }
    @Test func aLineRenamedToAStarterNameIsNotACopy() {
        // "Fun money" was deleted, then "Personal" renamed to it; another device's record of deleting Fun money arrives late.
        let fun = copy("Fun money", 5, byHand: true), late = copy("Fun money", 1)
        #expect(BudgetDuplicates.toDelete([fun], history: LineHistory([change("Personal", "Fun money", 9), change("Fun money", nil, removed: true, 8)]), starterNames: starters).isEmpty)
        #expect(BudgetDuplicates.toDelete([fun, late], history: LineHistory([change("Fun money", nil, removed: true, 8)]), starterNames: starters) == [late.id])
        // With no record left, an older untouched starter copy still doesn't win over the person's own line.
        #expect(BudgetDuplicates.toDelete([late, fun], history: LineHistory([]), starterNames: starters) == [late.id])
        // Fuel became Gas, then Personal became Fuel: with the old record still here, Personal's entries go to Fuel, not on to Gas.
        let history = LineHistory([change("Fuel", "Gas", 8), change("Personal", "Fuel", 9)])
        #expect(BudgetDuplicates.toDelete([copy("Gas", 1, byHand: true), copy("Fuel", 1, byHand: true)], history: history, starterNames: starters).isEmpty)
        #expect(history.correction(for: "Personal", live: ["Gas", "Fuel"]) == "Fuel" && history.correction(for: "Personal", live: ["Gas"]) == "Gas")
    }
    @Test func sameNamedCopiesKeepTheOldest() {
        let old = copy("Fuel", 1), new = copy("fuel", 2), other = copy("Personal", 1)
        #expect(BudgetDuplicates.toDelete([new, old, other], history: LineHistory([]), starterNames: starters) == [new.id])
    }
    @Test func theOrderStaysAlphabeticalUntilItIsChanged() {
        func line(_ name: String, _ group: String, _ order: Int = 0) -> LinePlace { LinePlace(id: UUID(), name: name, group: group, order: order) }
        var lines = [line("Rent", "Home"), line("Fuel", "Car"), line("Tires", "Car"), line("Insurance", "Car")]
        #expect(PlanOrder.sorted(lines).map(\.name) == ["Fuel", "Insurance", "Tires", "Rent"])
        func apply(_ numbers: [UUID: Int]) { for i in lines.indices { lines[i].order = numbers[lines[i].id] ?? 0 } }
        apply(PlanOrder.moving(group: "Home", by: -1, in: lines))
        #expect(PlanOrder.sorted(lines).map(\.name) == ["Rent", "Fuel", "Insurance", "Tires"])
        apply(PlanOrder.moving(in: "Car", from: [2], to: 0, lines: lines))
        #expect(PlanOrder.sorted(lines).map(\.name) == ["Rent", "Tires", "Fuel", "Insurance"])
        apply(PlanOrder.moving(in: "Car", from: [0], to: 3, lines: lines))
        #expect(PlanOrder.sorted(lines).map(\.name) == ["Rent", "Fuel", "Insurance", "Tires"])
        let before = lines
        apply(PlanOrder.moving(group: "Home", by: -1, in: lines))   // already first
        #expect(PlanOrder.sorted(lines).map(\.name) == PlanOrder.sorted(before).map(\.name))
        apply(PlanOrder.moving(in: "Nowhere", from: [0], to: 1, lines: lines))
        #expect(PlanOrder.sorted(lines).map(\.name) == PlanOrder.sorted(before).map(\.name))
    }
}

@Suite struct PauseTests {
    @Test func aDayIsTwentyFourHoursEvenWhenTheClocksChange() {
        let la = zone("America/Los_Angeles"), parked = d(2026, 10, 31, 20, in: la)     // clocks go back overnight
        #expect(!PausePolicy.isReady(parked, now: d(2026, 11, 1, 18, 59, in: la)))
        #expect(PausePolicy.isReady(parked, now: d(2026, 11, 1, 19, in: la)))
    }
    @Test func timeLeftNeverSaysZeroOrMoreThanADay() {
        let parked = d(2026, 12, 1)
        #expect(PausePolicy.timeLeft(parked, now: parked) == "About 24 hours left")
        #expect(PausePolicy.timeLeft(parked, now: parked.addingTimeInterval(-9_999_999)) == "About 24 hours left")
        #expect(PausePolicy.timeLeft(parked, now: parked.addingTimeInterval(23 * 3600)) == "About 1 hour left")
        #expect(PausePolicy.timeLeft(parked, now: parked.addingTimeInterval(86_400 - 90)) == "2 minutes left")
        #expect(PausePolicy.timeLeft(parked, now: parked.addingTimeInterval(86_400 - 1)) == "1 minute left")
        #expect(PausePolicy.timeLeft(parked, now: parked.addingTimeInterval(86_400)) == "The 24 hours are up")
    }
    @Test func onlyWhatWasLetGoCountsAsKept() {
        let items: [(status: String, amount: Double, decidedAt: Date?)] = [("letGo", 40, d(2026, 12, 3)), ("bought", 99, d(2026, 12, 3)), ("waiting", 50, nil), ("wanted", 20, nil), ("letGo", 10.5, d(2026, 11, 3))]
        #expect(PausePolicy.kept(items) == (2, 50.5))
        #expect(PausePolicy.kept(items, from: d(2026, 12, 1), to: d(2026, 12, 8)) == (1, 40))
    }
    @Test func remindersAreOnlyForPausesStillRunning() {
        let now = d(2026, 12, 2), a = UUID(), b = UUID()
        let plans = ReminderSchedule.pauses([(a, "Headphones", 180, d(2026, 12, 1, 18)), (b, "Shoes", 90, d(2026, 12, 1, 6))], now: now)
        #expect(plans.map(\.id) == ["pause|\(a.uuidString)"])
        #expect(plans[0].date == d(2026, 12, 2, 18))
        #expect(plans[0].screen == .pauses)
        #expect(!plans[0].withoutDetails.title.contains("Headphones") && !plans[0].withoutDetails.body.contains("180"))
        #expect(plans[0].withoutDetails.screen == .pauses)
    }
}

@Suite struct LeanPlanTests {
    private func line(_ name: String, _ planned: Double, used: Double = 0, _ order: Int) -> LeanLine { LeanLine(id: UUID(), name: name, planned: planned, used: used, order: order) }

    @Test func thisMonthOnlyUnspentMoneyCanBeTrimmed() {
        let plan = LeanPlan.suggest(short: 250, monthsAway: 0, lines: [line("Dining", 200, used: 150, 2), line("Fun", 300, used: 100, 1)])
        #expect(plan.trims.map(\.name) == ["Fun", "Dining"])       // the person's order
        #expect(plan.trims.map(\.trim) == [200, 50])
        #expect(plan.trims.map(\.newAmount) == [100, 150])
        #expect(plan.stillShort == 0)
        #expect(LeanPlan.suggest(short: 400, monthsAway: 0, lines: [line("Dining", 200, used: 150, 2), line("Fun", 300, used: 100, 1)]).stillShort == 150)
        // Everyday lines share a pot: another one went over, so only $100 of Fun's $200 is still there.
        let fun = LeanLine(id: UUID(), name: "Fun", planned: 200, used: 0, isEveryday: true), over = LeanPlan.suggest(short: 200, monthsAway: 0, lines: [fun], everydayLeft: 100)
        #expect(over.trims.first?.trim == 100 && over.stillShort == 100)
        #expect(LeanPlan.suggest(short: 10, monthsAway: 0, lines: [line("Dining", 200, used: 260, 1)]).trims.isEmpty)
    }
    @Test func aLaterShortMonthSpreadsTheTrim() {
        // $600 short two months out: $200 off each of three months.
        let plan = LeanPlan.suggest(short: 600, monthsAway: 2, lines: [line("Fun", 300, 1), line("Dining", 200, 2)])
        #expect(plan.trims.map(\.trim) == [200])
        #expect(plan.trims.map(\.saves) == [600])
        #expect(plan.months == 3)
        // Mostly spent already this month: later months carry it.
        let late = LeanPlan.suggest(short: 600, monthsAway: 2, lines: [line("Fun", 300, used: 290, 1)])
        #expect(late.trims.map(\.trim) == [295])
        #expect(late.stillShort == 0)
        #expect(LeanPlan.suggest(short: 700, monthsAway: 2, lines: [line("Fun", 300, used: 290, 1)]).stillShort == 90)
    }
    @Test func trimsAreWholeDollarsAndNeverMoreThanTheLine() {
        #expect(LeanPlan.suggest(short: 42.17, monthsAway: 0, lines: [line("Fun", 300, 1)]).trims.map(\.trim) == [43])
        #expect(LeanPlan.suggest(short: 42.17, monthsAway: 0, lines: [line("Fun", 42.5, 1)]).trims.map(\.trim) == [42.5])
        #expect(LeanPlan.suggest(short: 0, monthsAway: 0, lines: [line("Fun", 300, 1)]).trims.isEmpty)
        #expect(LeanPlan.suggest(short: 100, monthsAway: 0, lines: []).stillShort == 100)
        for short in stride(from: 1.0, through: 2000, by: 37.13) {
            for away in 0...4 {
                let lines = [line("A", 120, used: 70, 1), line("B", 300.55, used: 10.10, 2), line("C", 80, used: 90, 3)]
                let plan = LeanPlan.suggest(short: short, monthsAway: away, lines: lines)
                #expect(plan.trims.allSatisfy { $0.trim > 0 && $0.trim <= $0.planned + 0.001 && $0.newAmount >= -0.001 })
                if plan.stillShort == 0 { #expect(plan.trims.reduce(0) { $0 + $1.saves } >= short - 0.51) }
            }
        }
    }
    @Test func aTrimmedLineGoesBackOnlyIfNobodyChangedItSince() {
        #expect(LeanPlan.canRestore(current: 100, trimmed: 100, original: 300))
        #expect(!LeanPlan.canRestore(current: 140, trimmed: 100, original: 300))
        #expect(!LeanPlan.canRestore(current: 100, trimmed: nil, original: nil))
        #expect(LeanPlan.isOver(until: "2026-12", now: d(2027, 1, 1), calendar: utc))
        #expect(!LeanPlan.isOver(until: "2026-12", now: d(2026, 12, 31), calendar: utc))
        #expect(!LeanPlan.isOver(until: "", now: d(2027, 1, 1), calendar: utc))
    }
}

@Suite struct BankReviewTests {
    @Test func theBadgeCountsWhatCanBeDecidedNow() {
        let items = [("a", false), ("b", true), ("c", false), ("d", false)].map { (id: $0.0, pending: $0.1) }
        #expect(BankReview.awaiting(items, imported: ["a"], skipped: ["d"]) == (2, 1))
        #expect(BankReview.awaiting([], imported: [], skipped: []) == (0, 0))
    }
    @Test func itAsksOnlyWhenItCouldHelp() {
        let now = d(2026, 12, 5)
        func ask(_ enabled: Bool = true, _ signedIn: Bool = true, _ connected: Bool? = true, ok: TimeInterval? = nil, tried: TimeInterval? = nil) -> Bool {
            BankReview.shouldSync(enabled: enabled, signedIn: signedIn, lastKnownConnected: connected, lastSuccess: ok.map { now.addingTimeInterval(-$0) }, lastAttempt: tried.map { now.addingTimeInterval(-$0) }, now: now)
        }
        #expect(ask())
        #expect(!ask(false)); #expect(!ask(true, false))
        #expect(!ask(true, true, false, ok: 23 * 3600)); #expect(ask(true, true, false, ok: 25 * 3600))
        #expect(ask(true, true, nil))
        #expect(!ask(ok: 3600, tried: 3600)); #expect(ask(ok: 4 * 3600, tried: 4 * 3600))
        #expect(!ask(ok: 4 * 3600, tried: 60)); #expect(ask(ok: 4 * 3600, tried: 1000))      // a failed try waits 15 minutes
        #expect(ask(ok: -5000, tried: -5000))                                                 // the clock was set back
    }
}

@Suite struct WeeklyCheckInTests {
    private func buy(_ amount: Double, _ category: String, _ day: Date, necessary: Bool = true, scope: String = "personal") -> WeekSummary.Purchase { .init(entry: spend(amount, category, day, scope: scope), necessary: necessary) }

    @Test func theHeadlineAddsUp() {
        let week = WeeklyCheckIn.week(containing: d(2026, 12, 9), calendar: utc), day = d(2026, 12, 8)
        func headline(_ all: [WeekSummary.Purchase]) -> String { WeeklyCheckIn.summary(purchases: all, byCategory: all.map(\.entry), pauses: [], week: week, now: d(2026, 12, 20), calendar: utc).headline }
        #expect(headline([buy(60, "Food", day), buy(-60, "Food", day)]) == "As much came back in refunds as went out this week.")
        #expect(headline([buy(60, "Food", day), buy(-80, "Food", day)]) == "More came back in refunds than went out this week.")
        // $50 of treats, and $30 back for last week's groceries: $50 can't be part of $20.
        #expect(headline([buy(50, "Fun", day, necessary: false), buy(-30, "Food", day)]) == "You spent \(20.0.money) this week after refunds, with \(50.0.money) going to things that were nice to have.")
        #expect(headline([buy(50, "Food", day), buy(20, "Fun", day, necessary: false), buy(-20, "Fun", day, necessary: false)]) == "You spent \(50.0.money) this week.")
    }

    @Test func addsUpOneWeekOfPersonalSpending() {
        let week = WeeklyCheckIn.week(containing: d(2026, 12, 9), calendar: utc)      // Sun Dec 6 – Sat Dec 12
        #expect(week.start == d(2026, 12, 6, 0)); #expect(week.end == d(2026, 12, 13, 0))
        let all = [buy(50, "Groceries", d(2026, 12, 6, 0)), buy(30, "Fun", d(2026, 12, 12, 23), necessary: false), buy(-10, "Fun", d(2026, 12, 8), necessary: false),
                   buy(500, "Travel", d(2026, 12, 9), scope: "business"), buy(20, "Fuel", d(2026, 12, 5)), buy(70, "Fuel", d(2026, 12, 13, 0))]
        let summary = WeeklyCheckIn.summary(purchases: all, byCategory: all.map(\.entry), pauses: [("letGo", 25, d(2026, 12, 7))], week: week, now: d(2026, 12, 20), calendar: utc)
        #expect(summary.spent == 70); #expect(summary.notNecessary == 20); #expect(summary.notNecessaryCount == 1); #expect(summary.count == 3)
        #expect(summary.topCategory?.name == "Groceries"); #expect(summary.weekBefore == 20); #expect(summary.letGo == (1, 25))
        // Partway through, an entry dated later this week hasn't happened.
        #expect(WeeklyCheckIn.summary(purchases: all, byCategory: all.map(\.entry), pauses: [], week: week, now: d(2026, 12, 9), calendar: utc).spent == 40)
    }
    @Test func theWordsAreKindWhateverTheNumbers() {
        let week = WeeklyCheckIn.week(containing: d(2026, 12, 9), calendar: utc)
        for all in [[], [buy(50, "Groceries", d(2026, 12, 7))], [buy(900, "Fun", d(2026, 12, 7), necessary: false)], [buy(-20, "Fun", d(2026, 12, 7))]] {
            let summary = WeeklyCheckIn.summary(purchases: all, byCategory: all.map(\.entry), pauses: [], week: week, now: d(2026, 12, 20), calendar: utc)
            let words = (summary.headline + " " + summary.note).lowercased()
            #expect(!words.isEmpty)
            for scold in ["waste", "too much", "should", "overspent", "bad", "unnecessary", "fail"] { #expect(!words.contains(scold)) }
        }
    }
    @Test func weeksFollowDaylightSavingAndTheLocale() {
        let la = zone("America/Los_Angeles"), fall = WeeklyCheckIn.week(containing: d(2026, 11, 3, in: la), calendar: la)
        #expect(fall.duration == 7 * 86_400 + 3600)
        #expect(WeeklyCheckIn.week(before: fall, calendar: la).end == fall.start)
        var monday = utc; monday.firstWeekday = 2
        #expect(WeeklyCheckIn.week(containing: d(2026, 12, 6), calendar: monday).start == d(2026, 11, 30, 0))
    }
    @Test func theReminderComesWhenTheWeekIsOver() {
        #expect(WeeklyCheckIn.nextReminder(now: d(2026, 12, 9), calendar: utc) == d(2026, 12, 13, 9))
        #expect(WeeklyCheckIn.nextReminder(now: d(2026, 12, 13, 8), calendar: utc) == d(2026, 12, 13, 9))
        #expect(WeeklyCheckIn.nextReminder(now: d(2026, 12, 13, 9), calendar: utc) == d(2026, 12, 20, 9))
        #expect(ReminderSchedule.weekly(now: d(2026, 12, 9), calendar: utc)?.screen == .checkIn)
    }
}

@Suite struct MileageTests {
    /// irs.gov/tax-professionals/standard-mileage-rates and IR-2026-155 (Dec 28, 2026), read December 30, 2026.
    @Test func ratesMatchTheIRSByTripDate() {
        func rate(_ y: Int, _ m: Int, _ day: Int) -> Double { MileageRate.on(d(y, m, day), calendar: utc).rate.perMile }
        #expect(rate(2026, 1, 1) == 0.725); #expect(rate(2026, 6, 30) == 0.725)
        #expect(rate(2026, 7, 1) == 0.76); #expect(rate(2026, 12, 31) == 0.76)
        #expect(rate(2027, 1, 1) == 0.765); #expect(rate(2027, 12, 31) == 0.765)
        #expect(rate(2025, 5, 5) == 0.70); #expect(rate(2024, 5, 5) == 0.67); #expect(rate(2023, 5, 5) == 0.655)
        #expect(MileageRate.on(d(2026, 3, 1), calendar: utc).rate.label == "72.5¢"); #expect(MileageRate.on(d(2026, 8, 1), calendar: utc).rate.label == "76¢")
    }
    @Test func aYearWithoutAnOfficialRateSaysSo() {
        let later = MileageRate.on(d(2028, 2, 1), calendar: utc), earlier = MileageRate.on(d(2020, 2, 1), calendar: utc)
        #expect(!later.isPublished && later.rate.tenthsOfCent == 765)
        #expect(!earlier.isPublished && earlier.rate.from == "2023-01-01")
        #expect(MileageLog.summary([MileageEntry(date: d(2028, 2, 1), miles: 10)], calendar: utc).usesFallback)
        #expect(ScheduleC.report(entries: [], trips: [MileageEntry(date: d(2028, 2, 1), miles: 10)], year: 2028, calendar: utc).lines[0].note?.contains("confirm") == true)
    }
    @Test func theRatePeriodsHaveNoGapsOrOverlaps() {
        let sorted = MileageRate.published.sorted { $0.from < $1.from }
        var day = d(2023, 1, 1)
        while day < d(2028, 1, 1) {
            let key = utc.dayKey(for: day)
            #expect(sorted.filter { $0.from <= key && key <= $0.through }.count == 1)
            day = utc.date(byAdding: .day, value: 1, to: day)!
        }
    }
    @Test func deductionsAreExactToTheCent() {
        #expect(MileageEntry(date: d(2026, 3, 1), miles: 100).deduction(calendar: utc) == 72.5)
        #expect(MileageEntry(date: d(2026, 3, 1), miles: 33.3).deduction(calendar: utc) == 24.14)     // 24.1425
        #expect(MileageEntry(date: d(2027, 3, 1), miles: 1).deduction(calendar: utc) == 0.77)         // 0.765
        #expect(MileageEntry(date: d(2027, 3, 1), miles: -5).deduction(calendar: utc) == 0)
        #expect(MileageLog.total(oneWay: 21.35, roundTrip: true) == 42.7)
        #expect(MileageLog.total(oneWay: 21.35, roundTrip: false) == 21.35)
    }
    @Test func onlySensibleDistancesAreAccepted() {
        #expect(MileageLog.miles("42.5", locale: us) == 42.5); #expect(MileageLog.miles("1,204", locale: us) == 1204)
        for text in ["", "0", "-4", "$42", "12 mi", "9000", "abc"] { #expect(MileageLog.miles(text, locale: us) == nil) }
    }
    @Test func mileageLowersProfitAndTaxButNoBalance() {
        let job = UUID(), booking = UUID(), day = d(2026, 9, 10)
        let entries = [LedgerEntry(date: day, amount: 10_000, category: "Intervention income", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: job, title: "Smith"),
                       spend(1000, "Travel", day, scope: "business", job: job)]
        let trips = MileageLog.resolve([MileageEntry(date: day, miles: 500, jobID: booking), MileageEntry(date: d(2026, 2, 1), miles: 100)], paidJobs: [booking: job])
        let summary = JobProfit.summaries(entries: entries, trips: trips, year: 2026, calendar: utc)[0]
        #expect(summary.mileage == 380); #expect(summary.expenses == 1000); #expect(summary.profit == 8620)
        #expect(JobProfit.totals([summary]).profit == 8620)
        let report = ScheduleC.report(entries: entries, trips: trips, year: 2026, calendar: utc)
        #expect(report.lines.map(\.line) == ["9", "24a"]); #expect(report.lines[0].amount == 452.5); #expect(report.netProfit == 8547.5)
        #expect(ScheduleC.report(entries: entries, trips: trips, year: 2025, calendar: utc).lines.isEmpty)
        // Less tax to set aside, and a trip dated tomorrow doesn't count yet.
        let without = EstimatedTax.setAsideRate(entries: entries, profile: TaxProfile(), year: 2026, now: d(2026, 9, 30), calendar: utc)
        let with = EstimatedTax.setAsideRate(entries: entries, trips: trips, profile: TaxProfile(), year: 2026, now: d(2026, 9, 30), calendar: utc)
        let future = EstimatedTax.setAsideRate(entries: entries, trips: [MileageEntry(date: d(2026, 10, 1), miles: 900)], profile: TaxProfile(), year: 2026, now: d(2026, 9, 30), calendar: utc)
        #expect(with < without); #expect(future == without)
        // Cash: the business ledger's movement is only what was really received and spent.
        #expect(entries.compactMap { CloseLedger.business.movement($0) }.reduce(0, +) == 9000)
    }
    @Test func likelyCarCostsAreFlaggedButParkingIsNot() {
        for title in ["CHEVRON 0093", "Shell Oil 5744", "Shell", "Gas", "Jiffy Lube #22", "Discount Tires", "AutoZone 88"] { #expect(MileageLog.looksLikeCarCost(title), "\(title)") }
        for title in ["Airport parking", "Bridge toll", "Las Vegas hotel", "Shell Beach Inn", "Delta", "Vegas gasworks tour", "Hertz"] { #expect(!MileageLog.looksLikeCarCost(title), "\(title)") }
        let trips = [MileageEntry(date: d(2026, 5, 1), miles: 10)]
        let expenses = [spend(60, "Travel", d(2026, 5, 2), scope: "business", title: "Chevron"), spend(60, "Fuel", d(2026, 5, 2), title: "Chevron"), spend(60, "Travel", d(2025, 5, 2), scope: "business", title: "Chevron")]
        #expect(MileageLog.possibleDoubleCounts(expenses: expenses, trips: trips, calendar: utc).count == 1)
        #expect(MileageLog.possibleDoubleCounts(expenses: expenses, trips: [], calendar: utc).isEmpty)
    }
}

@Suite struct AppLockTests {
    @Test func locksOnOpeningAndAfterTheGracePeriod() {
        #expect(!AppLockPolicy.shouldLock(enabled: false, away: nil))
        #expect(AppLockPolicy.shouldLock(enabled: true, away: nil))
        #expect(!AppLockPolicy.shouldLock(enabled: true, away: .seconds(59)))
        #expect(AppLockPolicy.shouldLock(enabled: true, away: .seconds(60)))
    }
    @Test func nobodyIsLockedOutWithoutAPasscode() {
        #expect(AppLockPolicy.outcome(success: false, passcodeNotSet: true) == .noPasscode)
        #expect(AppLockPolicy.outcome(success: false, passcodeNotSet: false) == .stayLocked)
        #expect(AppLockPolicy.outcome(success: true, passcodeNotSet: false) == .unlocked)
    }
}
