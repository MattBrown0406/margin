import Foundation
import Testing
@testable import MarginLogic

private func zone(_ id: String) -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: id)!; return c }
private let utc = zone("UTC")
private func d(_ y: Int, _ m: Int, _ day: Int, _ h: Int = 12, in calendar: Calendar = utc) -> Date { calendar.date(from: DateComponents(year: y, month: m, day: day, hour: h))! }

@Suite struct AuditAffordabilityTests {
    private func forecast(planned: Double, received: Double) -> [ForecastMonth] {
        [ForecastMonth(monthStart: d(2026, 12, 1, 0), receivedNet: received, expectedNet: 0, planned: planned, jobs: [], overdueJobs: [], cumulative: received - planned)]
    }

    @Test func aPurchaseOfExactlyWhatIsLeftFits() {
        // 1000 − (300.1 + 299.9 + 299.8 + 0.1 + 0.1) is $100.00, but a hair under it as a Double.
        let spent = [300.1, 299.9, 299.8, 0.1, 0.1].reduce(0, +), left = 1000 - spent
        for value in [left, 100 - 1e-9] {
            let safe = SafeToSpend(safeToday: 10, dailyAllowance: 10, spentToday: 0, flexibleLeft: value, flexibleLimit: 1000, daysLeft: 10)
            let verdict = Affordability.evaluate(amount: 100, in: d(2026, 12, 1), now: d(2026, 12, 20), safe: safe, forecast: forecast(planned: 1000, received: 1000), calendar: utc)
            #expect(verdict.level == .tight)
            #expect((verdict.newDailyAllowance ?? -1) >= 0)
        }
    }

    @Test func aPlanFundedToTheCentIsNotCalledUnfunded() {
        let safe = SafeToSpend(safeToday: 50, dailyAllowance: 50, spentToday: 0, flexibleLeft: 500, flexibleLimit: 500, daysLeft: 10)
        let received = 1000 - 1e-9
        let verdict = Affordability.evaluate(amount: 20, in: d(2026, 12, 1), now: d(2026, 12, 20), safe: safe, forecast: forecast(planned: 1000, received: received), calendar: utc)
        #expect(verdict.level == .comfortable)
        #expect(verdict.details.count == 1)     // no "assumes $0 of booked Net"
    }
}

@Suite struct AuditNetCarryTests {
    @Test func lateNetSurvivesAMonthFundedByTheMonthBefore() {
        // $3,000 on Dec 29 funds January; $4,000 on Jan 29 funds February. Assigning December's money in January
        // must not use up January's.
        let nets = [(date: d(2026, 12, 29), amount: 3000.0), (date: d(2027, 1, 29), amount: 4000.0)]
        let assigned = ["2027-01": 3000.0]
        #expect(NetCarry.carriedIn(nets: nets, assigned: [:], now: d(2027, 1, 2), calendar: utc) == 3000)
        #expect(NetCarry.carriedIn(nets: nets, assigned: assigned, now: d(2027, 2, 1), calendar: utc) == 4000)
    }
    @Test func onlyTheLastFiveDaysCarryAndOnlyWhatIsUnassigned() {
        let nets = [(date: d(2027, 1, 5), amount: 2000.0), (date: d(2027, 1, 28), amount: 1000.0)]
        #expect(NetCarry.carriedIn(nets: nets, assigned: [:], now: d(2027, 2, 1), calendar: utc) == 1000)
        #expect(NetCarry.carriedIn(nets: nets, assigned: ["2027-01": 2600], now: d(2027, 2, 1), calendar: utc) == 400)
        #expect(NetCarry.carriedIn(nets: nets, assigned: ["2027-01": 9000], now: d(2027, 2, 1), calendar: utc) == 0)
        #expect(NetCarry.carriedIn(nets: nets, assigned: [:], now: d(2027, 3, 1), calendar: utc) == 0)     // it doesn't pile up
        #expect(NetCarry.carriedIn(nets: [], assigned: [:], now: d(2027, 2, 1), calendar: utc) == 0)
    }
}

@Suite struct AuditTaxTests {
    /// Rev. Proc. 2026-35 §4.01 prints the tax at the start of each bracket, which checks every bound below it.
    @Test func the2027TablesMatchTheIRS() {
        let t = TaxYearTable.forYear(2027)
        #expect(t.year == 2027)
        #expect(t.standardDeduction == [.single: 16_600, .marriedJoint: 33_200, .headOfHousehold: 24_925])
        #expect(t.socialSecurityWageBase == 192_300)
        #expect(abs(t.incomeTax(661_375, status: .single) - 199_237.75) < 0.01)
        #expect(abs(t.incomeTax(793_650, status: .marriedJoint) - 213_290.50) < 0.01)
        #expect(abs(t.incomeTax(661_350, status: .headOfHousehold) - 197_360.00) < 0.01)
        #expect(TaxYearTable.forYear(2026).year == 2026)
        #expect(TaxYearTable.forYear(2025).year == 2026)     // nothing older: the closest there is
        #expect(TaxYearTable.forYear(2030).year == 2027)     // the newest until it's updated
    }

    @Test func theForecastRateSurvivesNewYear() {
        // Tax set aside from every job in 2026; on Jan 2 nothing has paid yet in 2027.
        let entries = [LedgerEntry(date: d(2026, 6, 10), amount: 120_000, category: "Intervention income", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: UUID()),
                       LedgerEntry(date: d(2027, 1, 2), amount: 400, category: "Travel", isIncome: false, ledgerScope: "business")]
        let december = EstimatedTax.forecastSetAsideRate(entries: entries, profile: TaxProfile(), now: d(2026, 12, 31), calendar: utc)
        let january = EstimatedTax.forecastSetAsideRate(entries: entries, profile: TaxProfile(), now: d(2027, 1, 2), calendar: utc)
        #expect(december > 0.2)
        #expect(abs(january - december) < 0.01)
        // The year's own rate takes over with its first payment.
        let paid = entries + [LedgerEntry(date: d(2027, 1, 20), amount: 9000, category: "Intervention income", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: UUID())]
        #expect(EstimatedTax.forecastSetAsideRate(entries: paid, profile: TaxProfile(), now: d(2027, 1, 20), calendar: utc)
                == EstimatedTax.setAsideRate(entries: paid, profile: TaxProfile(), year: 2027, now: d(2027, 1, 20), calendar: utc))
    }
}

@Suite struct AuditDateTests {
    @Test func aChargeOnThe31stDoesNotDriftAfterAShortMonth() {
        let charge = RecurringCharge(key: "gym", name: "Gym", ledgerScope: "personal", category: "Fun money", cadence: .monthly, lastDate: d(2026, 12, 31), lastAmount: 40,
                                     typicalAmount: 40, nextDate: d(2027, 1, 31, 0), count: 4, previousAmount: nil, isFixedAmount: true, mayHaveStopped: false)
        let due = RecurringDetector.upcoming(recurring: [charge], bills: [], now: d(2027, 1, 5), until: d(2027, 4, 1), calendar: utc).map { utc.component(.day, from: $0.date) }
        #expect(due == [31, 28, 31])
    }

    @Test func theWidgetKeepsTodaysSpendingWhenThePersonFliesWest() {
        let denver = zone("America/Denver"), la = zone("America/Los_Angeles")
        let lines = [PlanLine(name: "Groceries", monthlyLimit: 310, isFlexible: true)]
        func spend(_ amount: Double, _ date: Date) -> LedgerEntry { LedgerEntry(date: date, amount: amount, category: "Groceries", isIncome: false, ledgerScope: "personal") }
        let morning = d(2026, 12, 29, 9, in: denver), afternoon = d(2026, 12, 29, 15, in: la)
        let snapshot = WidgetSnapshot(entries: [spend(100, d(2026, 12, 20, in: denver)), spend(40, morning)], lines: lines, now: morning, calendar: denver)
        #expect(snapshot.safeToSpend(at: morning, calendar: denver)?.safeToday == 30)      // (310 − 100) / 3 − 40
        #expect(snapshot.safeToSpend(at: afternoon, calendar: la)?.safeToday == 30)
        #expect(snapshot.safeToSpend(at: d(2026, 12, 30, 9, in: la), calendar: la)?.dailyAllowance == 85)
        // The first of the month, too: midnight in Denver is still the month before in Los Angeles.
        let first = WidgetSnapshot(entries: [], lines: lines, now: d(2026, 12, 1, 9, in: denver), calendar: denver)
        #expect(first.safeToSpend(at: d(2026, 12, 1, 15, in: la), calendar: la)?.dailyAllowance == 10)
        // Snapshots saved by an earlier version have no day key and still load.
        var old = snapshot; old.dayKey = nil
        #expect(old.safeToSpend(at: morning, calendar: denver)?.safeToday == 30)
    }
}
