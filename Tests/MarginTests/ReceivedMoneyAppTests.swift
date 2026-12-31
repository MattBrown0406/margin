import Foundation
import SwiftData
import Testing
import UserNotifications
@testable import Margin

/// Only money that has been received counts, worked out from the app's real records the way the screens do it.
@MainActor @Suite struct ReceivedMoneyAppTests {
    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }
    private let calendar = Calendar.current
    /// Mid-month, so "yesterday" and "tomorrow" stay in it.
    private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 12))!

    init() throws {
        container = try ModelContainer(for: MarginStore.schema, configurations: [ModelConfiguration(schema: MarginStore.schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        for (name, limit, flexible) in [("Mortgage", 3000.0, false), ("Food", 1500, true), ("Fun", 500, true), ("Tax reserve", 500, false)] {
            context.insert(BudgetCategory(name: name, icon: "circle", monthlyLimit: limit, colorHex: "000000", isFlexible: flexible, dueDay: name == "Mortgage" ? 3 : nil))
        }
        context.insert(BudgetCategory(name: "Car fund", icon: "circle", monthlyLimit: 500, colorHex: "000000", isFlexible: false, isFund: true))
        context.insert(FinanceSettings())
    }
    private func all<T: PersistentModel>(_ type: T.Type) throws -> [T] { try context.fetch(FetchDescriptor<T>()) }
    private func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: now)! }
    private func date(_ month: Int, _ day: Int) -> Date { calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))! }
    @discardableResult private func income(_ amount: Double, _ kind: String, _ date: Date, job: UUID = UUID()) -> UUID {
        context.insert(Transaction(title: "Job", amount: amount, date: date, category: "", isIncome: true, ledgerScope: kind == "gross" ? "business" : "personal", incomeKind: kind, jobID: job)); return job
    }
    private func spend(_ amount: Double, _ category: String, _ date: Date) { context.insert(Transaction(title: "Shop", amount: amount, date: date, category: category)) }
    private func allocate(_ amount: Double, _ target: String, _ kind: String, _ date: Date) {
        context.insert(NetAllocation(batchID: UUID(), date: date, monthStart: calendar.startOfMonth(for: date), target: target, kind: kind, amount: amount))
    }
    private func facts(_ now: Date? = nil) throws -> MoneyFacts {
        MoneyFacts(transactions: try all(Transaction.self), categories: try all(BudgetCategory.self), bookedJobs: try all(BookedJob.self), allocations: try all(NetAllocation.self),
                   taxPayments: try all(EstimatedTaxPayment.self), trips: [], settings: FinanceSettings.pick(try all(FinanceSettings.self)), now: now ?? self.now)
    }
    private func toAssign(_ now: Date? = nil) throws -> Double {
        NetAssignment.leftToAssign(entries: try all(Transaction.self).ledgerEntries, categories: try all(BudgetCategory.self), allocations: try all(NetAllocation.self), taxPayments: try all(EstimatedTaxPayment.self), settings: try all(FinanceSettings.self).first, now: now ?? self.now)
    }

    /// iOS reads date parts without a calendar in the phone's own, where the year may be 543 off.
    @Test func remindersSayWhichCalendarTheirDateIsIn() throws {
        let date = Calendar.books.startOfDay(for: .now).addingTimeInterval(3 * 86_400 + 9 * 3_600), trigger = Reminders.trigger(at: date)
        #expect(trigger.nextTriggerDate() == date)
        #expect(trigger.dateComponents.calendar?.identifier == .gregorian)
        #expect(trigger.dateComponents.calendar?.timeZone == .autoupdatingCurrent)      // 9 AM wherever the phone is by then
    }
    @Test func bookingsAndPayStillToComeChangeNothingButTheirOwnFigure() throws {
        income(4000, "net", day(-10)); spend(200, "Food", day(-2))
        let before = try facts()
        #expect(before.forecast[0].stillNeeded == 2000 && before.funding == FlexibleFunding(limit: 0, awaitingPay: 2000))
        context.insert(BookedJob(title: "Harbor", expectedGross: 9000, expectedNet: 6000, expectedDate: day(3)))
        // A paid job whose Net hasn't been moved, and a transfer dated ahead.
        let paid = income(8000, "gross", day(-1)), booking = BookedJob(title: "Bend", expectedGross: 8000, expectedNet: 5000, expectedDate: day(-1))
        booking.status = "paid"; booking.paidJobID = paid; context.insert(booking)
        income(700, "net", day(2))
        let after = try facts()
        #expect(after.forecast.map(\.stillNeeded) == before.forecast.map(\.stillNeeded)); #expect(after.forecast.map(\.cumulative) == before.forecast.map(\.cumulative))
        #expect(after.funding == before.funding); #expect(after.coverage == before.coverage); #expect(after.carry == before.carry)
        #expect(after.forecast[0].expectedNet == 11_700)
        #expect(after.nextIncome != nil)       // the date still orders bills in Assign Net
        #expect(try toAssign() == 4000)
        // On its day, the transfer counts.
        #expect(try facts(day(2)).forecast[0].receivedNet == 4700)
    }

    @Test func taxSetAsideFundsThePlanOnlyOnceItsGrossHasArrived() throws {
        income(5000, "net", day(-10))
        let job = income(9000, "gross", day(5)); allocate(2000, job.uuidString, AllocationKinds.grossTax, day(-1))
        #expect(try facts().forecast[0].planned == 6000)
        #expect(try facts(day(5)).forecast[0].planned == 5500)
    }

    @Test func leftoverRollsOverOnceAndNeverFundsTwoThings() throws {
        // October: $6,000 in, $4,500 spent. $500 of the flexible money is unspent and can pay for November's first days, or go to a fund.
        income(6000, "net", date(10, 5)); spend(3000, "Mortgage", date(10, 3)); spend(1500, "Food", date(10, 20))
        let first = date(11, 1)
        #expect(try facts(first).carry.money == 0 && facts(first).carry.unspent == 500)
        #expect(try facts(first).funding == FlexibleFunding(limit: 0, awaitingPay: 5500))
        income(5500, "net", first)
        #expect(try facts(first).funding == FlexibleFunding(limit: 2000, awaitingPay: 0))
        context.insert(NetAllocation(batchID: UUID(), date: first, monthStart: date(10, 1), target: "Car fund", kind: AllocationKinds.rollover, amount: 500))
        #expect(try facts(first).funding == FlexibleFunding(limit: 1500, awaitingPay: 500))
    }

    @Test func siriTheWidgetAndTodayAgree() throws {
        // `publish` uses the real clock, so keep to amounts that don't depend on the day.
        income(100, "net", .now)
        let spoken = try WidgetBridge.publish(from: context)
        #expect(spoken.safeToday == 0 && spoken.awaitingPay == 5900 && spoken.isHeldBack)
        let shown = WidgetSnapshot.load(from: UserDefaults(suiteName: WidgetSnapshot.appGroup))?.safeToSpend(at: .now)
        #expect(shown == nil || shown == spoken)      // no App Group in an unsigned test run
    }

    @Test func aFundsBalancePaysForItsOwnPurchases() throws {
        let fund = try #require(try all(BudgetCategory.self).first { $0.isFund })
        fund.fundBalance = 5000; allocate(1000, "Car fund", "fund", date(11, 2))      // $1,000 of the $5,000 went in this month
        income(20_000, "net", date(11, 1)); spend(9000, "Car fund", date(11, 10))
        let facts = try facts()
        #expect(facts.carry.held["Car fund"] == 4000)
        // $14,000 beyond the plan, less $500 saved past its line and the $4,000 the fund couldn't pay.
        #expect(facts.forecast[0].cumulative == 9500)
        // Taxes: set aside from Gross, assigned from Net, and typed in by hand.
        let settings = try #require(try all(FinanceSettings.self).first); settings.taxReserveAdjustment = 700
        let job = income(9000, "gross", date(10, 6)); allocate(300, job.uuidString, AllocationKinds.grossTax, date(10, 6))
        #expect(try self.facts().carry.held["Tax reserve"] == 1000)
    }

    @Test func aBillPaidLastMonthIsLeftOutOfThePlanEverywhere() throws {
        income(6000, "net", date(10, 5)); spend(3000, "Mortgage", date(10, 3)); spend(3000, "Mortgage", date(10, 30))
        let facts = try facts(date(11, 1))
        #expect(facts.carry.paidAhead == ["Mortgage": 3000])
        #expect(facts.plannedFromNetThisMonth == 3000 && facts.forecast[0].planned == 3000)
    }

    /// Five years at three purchases a day, some split, plus everything else Today works out.
    @Test func yearsOfEntriesStayQuick() throws {
        for back in 0..<1825 {
            for n in 0..<3 { spend(Double(n * 7 + 5), ["Food", "Fun", "Car fund"][n], day(-back)) }
            if back % 12 == 0 { income(2500, "net", day(-back)) }
        }
        let all = try self.all(Transaction.self)
        for (index, tx) in all.enumerated() where index % 20 == 0 && !tx.isIncome { tx.splitsJSON = PurchaseSplit.encode([SplitPart(category: "Mortgage", cents: 100)], scope: "personal") }
        try context.save()
        _ = try facts()
        func time(_ work: () throws -> Void) rethrows -> Double { let start = Date(); for _ in 0..<5 { try work() }; return Date().timeIntervalSince(start) / 5 }
        let entries = all.ledgerEntries, lines = try self.all(BudgetCategory.self)
        let fetch = try time { _ = try self.all(Transaction.self) }, read = time { _ = all.ledgerEntries }, carry = time { _ = NetAssignment.carry(entries: entries, categories: lines, allocations: [], taxPayments: [], settings: nil, now: now) }
        let each = try time { _ = try facts() }
        print("MONEYFACTS \(all.count) transactions: \(each) s each; fetch \(fetch), read \(read), carry \(carry)")
        #expect(each < 1)
        #expect(try facts().leftToAssign == toAssign())
    }

    @Test func raisingABalanceByHandCanBeTakenFromNet() throws {
        // `recordMoved` and `leftToAssign(in:)` read the store the way the forms do.
        income(9000, "net", day(-5))
        let fund = try all(BudgetCategory.self).first { $0.name == "Car fund" }!
        #expect(NetAssignment.leftToAssign(in: context, now: now) == 9000)
        fund.fundBalance = 2000; BudgetEditor.recordMoved(2000, to: "car fund", left: 9000, in: context, now: now)
        #expect(try all(NetAllocation.self).map { "\($0.target) \($0.kind) \($0.amount)" }.sorted() == ["Car fund extra 1500.0", "Car fund fund 500.0"])
        #expect(try facts().leftToAssign == 7000 && toAssign() == 7000)
        // Never more than there is to assign, and a goal takes it all as extra.
        BudgetEditor.recordMoved(50_000, to: "Peace", left: 7000, in: context, now: now)
        #expect(try toAssign() == 0 && all(NetAllocation.self).contains { $0.target == "Peace" && $0.kind == "extra" && $0.amount == 7000 })
        BudgetEditor.recordMoved(10, to: "Peace", left: 0, in: context, now: now)
        #expect(try all(NetAllocation.self).count == 3)
        #expect(try all(NetAllocation.self).allSatisfy(\.byHand))        // undoing gives the Net back and leaves the balance as typed
    }

    @Test func whatEarlierMonthsPutInAFundIsntTakenFromThisOne() throws {
        // October's plan put $500 in the car fund; nobody assigned it, so its balance still says $0.
        income(6000, "net", date(10, 2)); income(6000, "net", day(-10))
        #expect(NetAssignment.unshown("car fund", in: context, now: now) == 500)
        #expect(NetAssignment.unshown("Peace", in: context, now: now) == 0)
        // Assigning November's raises the balance and the fund alike.
        allocate(500, "Car fund", "fund", day(-1)); try all(BudgetCategory.self).first { $0.name == "Car fund" }!.fundBalance = 500
        #expect(NetAssignment.unshown("Car fund", in: context, now: now) == 500)
    }

    @Test func aTypedBalanceKnowsWhichPurchasesItReflects() throws {
        income(6000, "net", day(-10))
        let fund = try all(BudgetCategory.self).first { $0.name == "Car fund" }!
        func type(_ balance: Double, _ now: Date? = nil) throws { let old = fund.fundBalance; fund.fundBalance = balance; BudgetEditor.balanceTyped(fund, was: old, in: context, now: now ?? self.now) }
        func held(_ now: Date? = nil) throws -> Double { try facts(now).carry.held["Car fund"] ?? 0 }
        try type(5000)
        #expect(fund.fundBalanceDate == calendar.startOfDay(for: now) && fund.fundPaid.isEmpty)
        // A $1,800 repair the same day, then the balance brought down to match: taken off once. The month's plan weighs it.
        spend(1800, "Car fund", now); try type(3200)
        #expect(fund.fundPaid == ["2026-11": 1800] && fund.fundBalanceDate == calendar.endOfDay(for: now))
        #expect(try held() == 5000 && facts(date(12, 5)).carry.held["Car fund"] == 3200)
        // Another later, before the balance is typed again; raising it meanwhile doesn't say that one is reflected.
        spend(700, "Car fund", day(3)); try type(3300, day(4))
        #expect(fund.fundBalanceDate == calendar.endOfDay(for: now) && fund.fundPaid == ["2026-11": 1800])
        #expect(try held(date(12, 5)) == 2600)
        try type(2600, day(5))
        #expect(fund.fundPaid == ["2026-11": 2500]); #expect(try held(date(12, 5)) == 2600)
    }

    @Test func aBalanceLoweredBeforeItsPurchaseArrives() throws {
        // Brought down in the morning; the bank's record of the repair comes later the same day.
        income(6000, "net", day(-10))
        let fund = try all(BudgetCategory.self).first { $0.name == "Car fund" }!
        fund.fundBalance = 900; BudgetEditor.balanceTyped(fund, was: 0, in: context, now: day(-5))
        fund.fundBalance = 300; BudgetEditor.balanceTyped(fund, was: 900, in: context, now: now)
        spend(600, "Car fund", now)
        #expect(fund.fundPaid == ["2026-11": 600] && fund.fundBalanceDate == calendar.endOfDay(for: now))
        #expect(try facts(date(12, 5)).carry.held["Car fund"] == 300)
    }

    @Test func aTaxPaymentBiggerThanTheReserveTakesTheRestFromNet() throws {
        income(9000, "net", day(-10)); allocate(500, "Tax reserve", "tax", day(-9))
        let before = try facts(date(12, 3)).carry.money
        context.insert(EstimatedTaxPayment(date: day(-1), amount: 2000, taxYear: 2026, isState: false, reserveUsed: 500))
        #expect(try facts(date(12, 3)).carry.money == before - 1500)
        #expect(try facts().forecast[1].covered == before - 1500)
    }

    @Test func withNoPayRecordedThePlanStandsAlone() throws {
        spend(100, "Food", day(-1))
        #expect(try facts().funding == nil && !facts().tracksPay)
        #expect(try WidgetBridge.publish(from: context).awaitingPay == 0)
    }

    @Test func movingPayToAnEarlierMonthInTheEditorUsesTheSameRules() throws {
        income(3000, "net", day(-5)); allocate(2500, "Mortgage", "bill", day(-4))
        let nets = [(date: date(10, 29), amount: 3000.0)]
        let carry = NetAssignment.carry(entries: try all(Transaction.self).ledgerEntries, nets: nets, categories: try all(BudgetCategory.self), allocations: try all(NetAllocation.self), taxPayments: try all(EstimatedTaxPayment.self), settings: nil, now: now)
        #expect(carry.money == 3000)          // late October pay is November's
    }
}
