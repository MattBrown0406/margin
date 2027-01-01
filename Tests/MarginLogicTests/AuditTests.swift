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
        let received = 1000 - 1e-9
        let safe = SafeToSpend.make(limit: 500, spentBeforeToday: 0, spentToday: 0, funding: .of(flexible: 500, planned: 1000, inHand: received, unspent: 0, assigned: 0), now: d(2026, 12, 20), calendar: utc)
        let verdict = Affordability.evaluate(amount: 20, in: d(2026, 12, 1), now: d(2026, 12, 20), safe: safe, forecast: forecast(planned: 1000, received: received), calendar: utc)
        #expect(verdict.level == .comfortable)
        #expect(verdict.details.count == 1)     // no "$0 is still waiting for pay"
    }
}

@Suite struct AuditNetCarryTests {
    /// Each month's plan needs `plan`; assignments are to that plan's one line.
    private func carried(_ nets: [(date: Date, amount: Double)], assigned: [String: Double] = [:], plan: Double = 2000, now: Date) -> Double {
        NetCarry.carry(nets: nets, entries: [], lines: [PlanLine(name: "Rent", monthlyLimit: plan, isFlexible: false)],
                       assigned: assigned.map { NetAssigned(month: $0.key, target: "Rent", kind: "planned", amount: $0.value) }, taxLineName: "", now: now, calendar: utc).money
    }
    @Test func lateNetSurvivesAMonthFundedByTheMonthBefore() {
        // $3,000 on Dec 29 funds January; $4,000 on Jan 29 funds February. Assigning December's money in January
        // must not use up January's.
        let nets = [(date: d(2026, 12, 29), amount: 3000.0), (date: d(2027, 1, 29), amount: 4000.0)]
        #expect(carried(nets, plan: 3000, now: d(2027, 1, 2)) == 3000)
        #expect(carried(nets, assigned: ["2027-01": 3000], plan: 3000, now: d(2027, 2, 1)) == 4000)
    }
    @Test func earlyNetPaysForItsOwnMonthAndLateNetCarriesOnlyWhatIsUnassigned() {
        let nets = [(date: d(2027, 1, 5), amount: 2000.0), (date: d(2027, 1, 28), amount: 1000.0)]
        #expect(carried(nets, now: d(2027, 2, 1)) == 1000)
        #expect(carried(nets, assigned: ["2027-01": 2600], now: d(2027, 2, 1)) == 400)
        #expect(carried(nets, assigned: ["2027-01": 9000], now: d(2027, 2, 1)) == 0)
        #expect(carried(nets, now: d(2027, 3, 1)) == 0)     // it doesn't pile up: February's plan needed it
        #expect(carried([], now: d(2027, 2, 1)) == 0)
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

    @Test func payingExactlyWhatEachQuarterAskedShowsItPaid() {
        // The amount the payment sheet fills in, rounded to cents, quarter by quarter.
        for gross in stride(from: 40_000.0, through: 200_000, by: 1_237.31) {
            let report = ScheduleCReport(year: 2026, grossReceipts: gross, lines: [])
            func plan(_ paid: Double) -> EstimatedTaxPlan { EstimatedTax.plan(report: report, profile: TaxProfile(), paidFederal: paid, paidState: 0, reserve: 0, now: d(2027, 1, 10), calendar: utc) }
            let due = plan(0).recommendedFederal, quarter = (due / 4 * 100).rounded() / 100
            let last = (max(0, due - 3 * quarter) * 100).rounded() / 100
            let paid = [quarter, quarter, quarter, last].reduce(0, +)
            #expect(plan(paid).isPaid(through: 4))
            #expect(!plan(paid - 0.02).isPaid(through: 4))
        }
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
    private func charges(_ list: [(Double, Date)], category: String = "Fun", now: Date) -> RecurringCharge? {
        RecurringDetector.detect(entries: list.map { LedgerEntry(date: $0.1, amount: $0.0, category: category, isIncome: false, ledgerScope: "personal", title: "Gym") }, now: now, calendar: utc).first
    }
    @Test func aChargeOnThe31stComesBackToIt() {
        let gym = charges([(40, d(2026, 10, 31)), (40, d(2026, 11, 30)), (40, d(2026, 12, 31)), (40, d(2027, 1, 31)), (40, d(2027, 2, 28))], now: d(2027, 3, 2))
        #expect(gym?.nextDate == d(2027, 3, 31, 0))
        let due = RecurringDetector.upcoming(recurring: [gym].compactMap { $0 }, bills: [], now: d(2027, 3, 2), until: d(2027, 6, 1), calendar: utc).map { utc.component(.day, from: $0.date) }
        #expect(due == [31, 30, 31])
        #expect(charges([(40, d(2026, 10, 14)), (40, d(2026, 11, 14)), (40, d(2026, 12, 12))], now: d(2026, 12, 20))?.nextDate == d(2027, 1, 12, 0))
    }
    @Test func onlyASteadyPriceGoesUp() {
        #expect(charges([(90, d(2026, 1, 15)), (92, d(2026, 4, 15)), (110, d(2026, 7, 15))], now: d(2026, 7, 20))?.priceIncrease == nil)       // metered
        #expect(charges([(80, d(2024, 7, 15)), (95, d(2025, 7, 15))], now: d(2025, 7, 20)) == nil || charges([(80, d(2025, 7, 15)), (95, d(2026, 7, 15))], now: d(2026, 7, 20))?.priceIncrease == 15)
        let months = [d(2026, 9, 5), d(2026, 10, 5), d(2026, 11, 5), d(2026, 12, 5)]
        #expect(charges([(15.5, months[0]), (15.5, months[1]), (15.5, months[2]), (18, months[3])], now: d(2026, 12, 8))?.priceIncrease == 2.5)
        // Charged twice in a day: neither a new price nor a new cycle.
        let twice = charges([(16, months[0]), (16, months[1]), (16, months[2]), (16, months[3]), (16, months[3])], now: d(2026, 12, 8))
        #expect(twice?.lastAmount == 16 && twice?.priceIncrease == nil && twice?.count == 4)
    }
    @Test func scheduleCAddsUpInWholeCents() {
        let entries = [LedgerEntry(date: d(2026, 5, 1), amount: 1000, category: "", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: UUID())]
            + (0..<3).map { LedgerEntry(date: d(2026, 5, 2 + $0), amount: 10.05, category: "Meals", isIncome: false, ledgerScope: "business") }
        let report = ScheduleC.report(entries: entries, year: 2026, calendar: utc)
        for amount in report.lines.map(\.amount) + [report.netProfit] { #expect(abs((amount * 100).rounded() - amount * 100) < 1e-6) }
        #expect(PurchaseSplit.parts(amount: -5, category: "A", stored: #"{"scope":"personal","parts":[{"category":"B","cents":-9223372036854775808}]}"#, scope: "personal").count == 1)
    }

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

@Suite struct AuditSpokenForTests {
    private func entry(_ category: String, _ amount: Double, _ date: Date = d(2026, 12, 5)) -> LedgerEntry { LedgerEntry(date: date, amount: amount, category: category, isIncome: false, ledgerScope: "personal") }
    private let lines = [PlanLine(name: "Mortgage", monthlyLimit: 3150, isFlexible: false, dueDay: 3), PlanLine(name: "Groceries", monthlyLimit: 1850, isFlexible: true),
                         PlanLine(name: "Car repairs", monthlyLimit: 150, isFlexible: false, isFund: true), PlanLine(name: "Tax reserve", monthlyLimit: 850, isFlexible: false)]
    private func spokenFor(_ entries: [LedgerEntry], _ assigned: [(target: String, kind: String, amount: Double)] = [], taxFromGross: Double = 0, held: [String: Double] = [:]) -> Double {
        Affordability.spokenFor(entries: entries, lines: lines, assigned: assigned, taxLineName: "tax reserve", taxFromGross: taxFromGross, held: held, now: d(2026, 12, 20), calendar: utc).now
    }

    @Test func countsOverspendingAndNetSentBeyondThePlan() {
        #expect(spokenFor([entry("Mortgage", 3150), entry("Groceries", 1000)]) == 0)
        #expect(spokenFor([entry("Mortgage", 3150), entry("Groceries", 3000)]) == 1150)
        #expect(spokenFor([entry("Mortgage", 3200), entry("Old category", 40)]) == 90)
        #expect(spokenFor([entry("Groceries", 3000, d(2026, 11, 30))]) == 0)                      // last month's
        let repairs = [entry("Car repairs", 1800), entry("Tax reserve", 5000)]
        #expect(spokenFor(repairs, held: ["Car repairs": 1800, "Tax reserve": 5000]) == 0)        // paid from their own balances
        #expect(spokenFor(repairs) == 1650 + 4150)                                                // nothing saved: past this month's plan, it came from Net
        #expect(spokenFor([], [("Peace Number", "extra", 2000), ("Car repairs", "fund", 150)]) == 2000)
        #expect(spokenFor([], [("Car repairs", "fund", 400), ("Mortgage", "bill", 3150)]) == 250)
        // The tax line was assigned from Net, then a job's Gross covered it too: that Net is saved, not free.
        #expect(spokenFor([], [("Tax reserve", "tax", 850)]) == 0)
        #expect(spokenFor([], [("Tax reserve", "tax", 850)], taxFromGross: 2500) == 850)
        #expect(spokenFor([], [("Tax reserve", "tax", 500)], taxFromGross: 600) == 250)
        #expect(spokenFor([], taxFromGross: 2500) == 0)
    }

    @Test func nextMonthsBillPaidNowIsNotTakenFromNextMonthTwice() {
        let paid = [entry("Mortgage", 3150, d(2026, 12, 3)), entry("Mortgage", 3150, d(2026, 12, 31))]
        let both = Affordability.spokenFor(entries: paid, lines: lines, assigned: [], taxLineName: "", taxFromGross: 0, now: d(2026, 12, 31), calendar: utc)
        #expect(both.now == 3150 && both.later == 0)
        let over = Affordability.spokenFor(entries: [entry("Mortgage", 3150), entry("Mortgage", 200, d(2026, 12, 9))], lines: lines, assigned: [], taxLineName: "", taxFromGross: 0, now: d(2026, 12, 31), calendar: utc)
        #expect(over.now == 200 && over.later == 200)
    }

    @Test func aBookedJobsTaxSetAsideFreesNothingUntilItsGrossArrives() {
        // $8,000 of Net, all assigned (the $850 tax line too). A booked job's Gross would cover that line as well, if it pays.
        let plan = [PlanLine(name: "Mortgage", monthlyLimit: 5300, isFlexible: false), PlanLine(name: "Groceries", monthlyLimit: 1850, isFlexible: true), PlanLine(name: "Tax reserve", monthlyLimit: 850, isFlexible: false)]
        let net = LedgerEntry(date: d(2026, 11, 2), amount: 8000, category: "", isIncome: true, ledgerScope: "personal", incomeKind: "net", jobID: UUID())
        let entries = [net, entry("Groceries", 850, d(2026, 11, 5))], now = d(2026, 11, 10)
        let job = BookedJobInfo(id: UUID(), title: "Bend", expectedDate: d(2026, 11, 24), expectedGross: 6000, expectedNet: 3600)
        func forecast(setAside: [String: Double], _ spokenFor: Affordability.SpokenFor) -> [ForecastMonth] {
            CashFlowForecast.months(entries: entries, booked: [job], plannedMonthly: 8000, now: now, count: 1, taxLine: 850, setAsideByMonth: setAside, setAsideRate: 0.28, spokenFor: spokenFor, calendar: utc)
        }
        func spokenFor(taxFromGross: Double) -> Affordability.SpokenFor {
            Affordability.spokenFor(entries: entries, lines: plan, assigned: [("Tax reserve", "tax", 850)], taxLineName: "Tax reserve", taxFromGross: taxFromGross, now: now, calendar: utc)
        }
        let before = forecast(setAside: [:], spokenFor(taxFromGross: 0))
        #expect(before[0].planned == 8000 && before[0].cumulative == 0)
        let safe = SafeToSpend.compute(entries: entries, lines: plan, now: now, calendar: utc)
        #expect(Affordability.evaluate(amount: 1700, in: now, now: now, safe: safe, forecast: before, calendar: utc).level == .notYet)
        // Once the Gross is in and tax is set aside from it, the line is paid for twice: that Net is saved, still not free.
        let after = forecast(setAside: ["2026-11": 1680], spokenFor(taxFromGross: 850))
        #expect(after[0].planned == 7150 && after[0].gap == 850 && after[0].cumulative == 0)
        #expect(Affordability.evaluate(amount: 1700, in: now, now: now, safe: safe, forecast: after, calendar: utc).level == .notYet)
    }

    @Test func neverOffersMoneyThatIsSpokenFor() {
        let safe = SafeToSpend(safeToday: 0, dailyAllowance: 0, spentToday: 0, flexibleLeft: 300, flexibleLimit: 1850, daysLeft: 12)
        // $18,000 is in against an $8,000 plan: December and January are covered with $2,000 over.
        let net = LedgerEntry(date: d(2026, 12, 2), amount: 18_000, category: "", isIncome: true, ledgerScope: "personal", incomeKind: "net")
        func ask(_ amount: Double, month: Date, spokenFor: Double) -> AffordabilityVerdict {
            let forecast = CashFlowForecast.months(entries: [net], booked: [], plannedMonthly: 8000, now: d(2026, 12, 20), count: 2, spokenFor: .init(now: spokenFor, later: spokenFor), calendar: utc)
            return Affordability.evaluate(amount: amount, in: month, now: d(2026, 12, 20), safe: safe, forecast: forecast, calendar: utc)
        }
        #expect(ask(1500, month: d(2026, 12, 1), spokenFor: 0).level == .tight)
        #expect(ask(1500, month: d(2026, 12, 1), spokenFor: 2000).level == .notYet)
        #expect(ask(1500, month: d(2026, 12, 1), spokenFor: 2000).fitsInMonth == nil)
        #expect(ask(1500, month: d(2027, 1, 1), spokenFor: 0).level == .tight)
        #expect(ask(1500, month: d(2027, 1, 1), spokenFor: 2000).level == .notYet)
    }
}

@Suite struct AuditBillTests {
    private func pay(_ date: Date, _ amount: Double = 2650) -> LedgerEntry { LedgerEntry(date: date, amount: amount, category: "Mortgage", isIncome: false, ledgerScope: "personal", title: "Acme Mortgage") }

    @Test func aPaymentJustBeforeTheFirstCoversTheNewMonth() {
        let early = [pay(d(2026, 11, 29))]
        #expect(BillPayments.paid("Mortgage", dueDay: 1, planned: 2650, in: d(2026, 12, 2), entries: early, now: d(2026, 12, 2), calendar: utc) == 2650)
        #expect(BillPayments.paid("Mortgage", dueDay: 1, planned: 2650, in: d(2026, 12, 1), entries: early, now: d(2026, 11, 30), calendar: utc) == 2650)
        #expect(BillPayments.paid("Mortgage", dueDay: 12, planned: 2650, in: d(2026, 12, 2), entries: early, now: d(2026, 12, 2), calendar: utc) == 0)      // 13 days early: last month's
        #expect(BillPayments.paid("Mortgage", dueDay: 31, planned: 2650, in: d(2026, 11, 2), entries: early, now: d(2026, 11, 30), calendar: utc) == 2650)  // its own month
        #expect(BillPayments.paid("Mortgage", dueDay: 1, planned: 2650, in: d(2026, 12, 2), entries: early + [pay(d(2026, 12, 1), -2650)], now: d(2026, 12, 2), calendar: utc) == 0)
        #expect(BillPayments.paid("Mortgage", dueDay: 1, planned: 2650, in: d(2026, 12, 2), entries: [pay(d(2026, 12, 9))], now: d(2026, 12, 2), calendar: utc) == 0)     // not posted yet
    }

    @Test func alwaysPayingEarlyCountsOnePaymentPerBill() {
        func paid(_ payments: [LedgerEntry], _ month: Date, _ now: Date) -> Double { BillPayments.paid("Mortgage", dueDay: 3, planned: 2650, in: month, entries: payments, now: now, calendar: utc) }
        let both = [pay(d(2026, 11, 28)), pay(d(2026, 12, 29))]
        #expect(paid(both, d(2026, 12, 30), d(2026, 12, 30)) == 2650)
        #expect(paid(both, d(2027, 1, 1), d(2026, 12, 30)) == 2650)
        // The only one is January's: for December it would be 26 days late. It counts for one of them, never both, so December stays on the list.
        let only = [pay(d(2026, 12, 29))], bills = [(name: "Mortgage", dueDay: 3, amount: 2650.0, paidThisMonth: false)]
        #expect(paid(only, d(2026, 12, 30), d(2026, 12, 30)) == 0 && paid(only, d(2027, 1, 1), d(2026, 12, 30)) == 2650)
        let listed = RecurringDetector.upcoming(recurring: [], bills: bills, paidEarly: BillPayments.paidEarly(bills, entries: only, now: d(2026, 12, 30), calendar: utc), now: d(2026, 12, 30), until: d(2027, 1, 20), calendar: utc)
        #expect(listed.count == 1 && listed.first?.isOverdue == true)
        // Part of it in time, and the next one early.
        #expect(paid([pay(d(2026, 12, 2), 1000), pay(d(2026, 12, 29))], d(2026, 12, 30), d(2026, 12, 30)) == 1000)
        // A small charge in the same category isn't next month's bill.
        let small = [pay(d(2026, 12, 3)), pay(d(2026, 12, 28), 60)]
        #expect(paid(small, d(2027, 1, 1), d(2026, 12, 30)) == 0)
        #expect(paid(small, d(2026, 12, 1), d(2026, 12, 30)) == 2710)
    }

    @Test func noReminderForABillBillsCountsAsPaid() {
        // Paid Dec 22 for the 1st; the app is last opened a week later.
        let bills = [(name: "Mortgage", dueDay: 1, amount: 2650.0, paidThisMonth: true)], now = d(2026, 12, 29, 20)
        func reminders(_ entries: [LedgerEntry]) -> [String] {
            ReminderSchedule.plan(bills: bills, paidEarly: BillPayments.paidEarly(bills, entries: entries, now: now, calendar: utc), leftToAssign: 0, nextTaxDue: nil,
                                  includeBills: true, includeNet: false, includeTaxes: false, now: now, calendar: utc).map(\.id)
        }
        #expect(reminders([pay(d(2026, 12, 22))]) == ["bill|Mortgage|2027-02"])
        #expect(reminders([pay(d(2026, 12, 1)), pay(d(2026, 12, 28), 60)]) == ["bill|Mortgage|2027-01", "bill|Mortgage|2027-02"])   // $60 isn't the mortgage
    }

    @Test func aBillPaidEarlyIsNotListedAgain() {
        let bills = [(name: "Mortgage", dueDay: 1, amount: 2650.0, paidThisMonth: true)]
        func due(_ now: Date, _ until: Date, early: Set<String> = [], recurring: [RecurringCharge] = []) -> [Date] {
            RecurringDetector.upcoming(recurring: recurring, bills: bills, paidEarly: early, now: now, until: until, calendar: utc).map(\.date)
        }
        #expect(due(d(2026, 11, 30), d(2026, 12, 20)) == [d(2026, 12, 1, 0)])
        #expect(due(d(2026, 11, 30), d(2026, 12, 20), early: ["Mortgage"]) == [])
        #expect(due(d(2026, 11, 30), d(2027, 1, 2), early: ["Mortgage"]) == [d(2027, 1, 1, 0)])
        // The bank's own monthly charge on the 29th is the bill due on the 1st, not another one.
        let charge = RecurringCharge(key: "acme mortgage", name: "Acme Mortgage", ledgerScope: "personal", category: "Mortgage", cadence: .monthly, lastDate: d(2026, 11, 29, 0), lastAmount: 2650,
                                     typicalAmount: 2650, nextDate: d(2026, 12, 29, 0), count: 6, previousAmount: nil, isFixedAmount: true, mayHaveStopped: false)
        #expect(due(d(2026, 12, 2), d(2027, 1, 5), recurring: [charge]) == [d(2027, 1, 1, 0)])
        #expect(due(d(2026, 12, 2), d(2026, 12, 30), recurring: [charge]) == [d(2026, 12, 29, 0)])
    }
}

@Suite struct AuditBankLinkTests {
    @Test func aReconnectedCardIsRecognisedAsTheDebtAlreadyEntered() {
        typealias Row = (id: String, name: String, balance: Double?)
        let chase = [(name: "Chase Visa", balance: 4000.0)]
        #expect(BankLinks.lookalikes(debts: chase, accounts: [Row("b", "CHASE VISA", 3100)]) == ["b": "Chase Visa"])       // same name
        #expect(BankLinks.lookalikes(debts: chase, accounts: [Row("b", "Credit card", 4012)]) == ["b": "Chase Visa"])       // same balance, give or take
        #expect(BankLinks.lookalikes(debts: chase, accounts: [Row("b", "Credit card", 900), Row("c", "Loan", nil)]) == [:])
        #expect(BankLinks.lookalikes(debts: chase, accounts: [Row("a", "Other", 4000), Row("b", "Chase Visa", 10)]) == ["b": "Chase Visa"])   // name first, one account per debt
        #expect(BankLinks.lookalikes(debts: [(name: "Paid off", balance: 0)], accounts: [Row("a", "Other", 0)]) == [:])
        #expect(BankLinks.lookalikes(debts: [], accounts: [Row("a", "Other", 5)]) == [:])
    }

    @Test func connectedBalancesAreMissingWithoutASession() {
        #expect(!BankLinks.balancesExpected(lastKnownConnected: nil, hasImports: false, hasLinkedDebt: false))
        #expect(BankLinks.balancesExpected(lastKnownConnected: true, hasImports: false, hasLinkedDebt: false))
        #expect(BankLinks.balancesExpected(lastKnownConnected: nil, hasImports: true, hasLinkedDebt: false))      // a second device, never signed in
        #expect(!BankLinks.balancesExpected(lastKnownConnected: false, hasImports: true, hasLinkedDebt: false))   // every bank disconnected here
        #expect(BankLinks.balancesExpected(lastKnownConnected: false, hasImports: false, hasLinkedDebt: true))
    }
}

@Suite struct AuditDeletedGrossTests {
    @Test func netTakenOffABookingIsPutBackWhenItsTransferIsLinkedAgain() {
        let old = UUID(), other = UUID()
        let deleted = BookingNet.gone(expectedNet: 6000, ignored: [other], jobID: old, received: 2000)
        #expect(deleted.expectedNet == 4000)
        #expect(deleted.ignored.contains(old) && deleted.ignored.contains(other))
        let relinked = BookingNet.linked(expectedNet: deleted.expectedNet, ignored: deleted.ignored, from: old, amount: 2000, moreToLink: false)
        #expect(relinked?.expectedNet == 6000)
        #expect(relinked?.ignored == [other])
        // Two instalments are put back one at a time.
        let first = BookingNet.linked(expectedNet: 4000, ignored: deleted.ignored, from: old, amount: 500, moreToLink: true)
        #expect(first?.expectedNet == 4500 && first?.ignored == deleted.ignored)
        // Deleting that transfer too (the whole payment was a mistake) puts it back the same way.
        #expect(BookingNet.linked(expectedNet: 400, ignored: BookingNet.gone(expectedNet: 5400, ignored: [], jobID: old, received: 5000).ignored, from: old, amount: 5000, moreToLink: false)?.expectedNet == 5400)
        // "Not this one" on an ordinary transfer took nothing off, so nothing goes back.
        #expect(BookingNet.linked(expectedNet: 6000, ignored: [old], from: old, amount: 2000, moreToLink: false) == nil)
    }
    @Test func aTransferAlreadyTakenOffIsNotMatchedAgain() {
        let old = UUID(), job = UUID()
        var booking = BookedJobInfo(id: UUID(), title: "Bend", expectedDate: d(2026, 12, 10), expectedGross: 9000, expectedNet: 3000)
        let entries = [LedgerEntry(date: d(2026, 12, 11), amount: 3000, category: "", isIncome: true, ledgerScope: "personal", incomeKind: "net", jobID: old),
                       LedgerEntry(date: d(2026, 12, 10), amount: 9000, category: "", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: job, title: "Bend")]
        booking.ignoredPaymentIDs = [old]
        #expect(CashFlowForecast.expectedNet(open: [], paid: [(booking, job)], entries: entries, calendar: utc).map(\.expectedNet) == [3000])
        booking.ignoredPaymentIDs = []
        #expect(CashFlowForecast.expectedNet(open: [], paid: [(booking, job)], entries: entries, calendar: utc).isEmpty)
    }
}

@Suite struct AuditRolloverTests {
    @Test func monthsPaidForByTheMonthBeforeStillHaveALeftover() {
        // $5,000 on Nov 28 was assigned in December; $5,000 on Dec 29 is for January. December spent $4,100 and saved $500.
        #expect(NetCarry.leftover(flexibleLeft: 900, received: 5000, carriedIn: 5000, spent: 4100, saved: 500, carriedOut: 5000, rolled: 0) == 400)
        #expect(NetCarry.leftover(flexibleLeft: 300, received: 5000, carriedIn: 5000, spent: 4100, saved: 500, carriedOut: 5000, rolled: 100) == 200)
        // Money spent the month before is already out of `carriedIn`, so nothing is left to offer.
        #expect(NetCarry.leftover(flexibleLeft: 900, received: 0, carriedIn: 0, spent: 0, saved: 0, carriedOut: 0, rolled: 0) == 0)
    }
}

@Suite struct AuditTravelTests {
    @Test func aSavedMonthIsShownAsThatMonthAfterFlyingWest() {
        let ny = zone("America/New_York"), la = zone("America/Los_Angeles")
        let key = ny.monthKey(for: d(2026, 12, 3, in: ny))
        #expect(la.monthKey(for: ny.startOfMonth(for: d(2026, 12, 3, in: ny))) == "2026-11")     // why the saved date can't be shown
        #expect(la.startOfMonth(key: key).map(la.monthKey(for:)) == "2026-12")
        #expect(la.startOfMonth(key: "") == nil)
    }

    @Test func anEveningEntryKeepsItsDayInEveryTimeZone() {
        let la = zone("America/Los_Angeles")
        let dinner = la.entryDate(for: d(2026, 12, 31, 22, in: la))
        for id in ["America/Los_Angeles", "America/New_York", "Europe/London", "Pacific/Honolulu"] {
            #expect(zone(id).dayKey(for: dinner) == "2026-12-31")
        }
        #expect(la.entryDate(for: d(2026, 12, 31, 12, in: la)) == d(2026, 12, 31, 12, in: la))     // bank imports, already at noon
        // Entries made the same day keep their order.
        let times = [0, 9, 12, 23].map { la.entryDate(for: d(2026, 12, 31, $0, in: la)) }
        #expect(times == times.sorted() && Set(times).count == 4)
        // The clock change doesn't move the day either.
        #expect(la.dayKey(for: la.entryDate(for: d(2027, 3, 14, 23, in: la))) == "2027-03-14")
        // The year a job's Gross belongs to.
        let job = LedgerEntry(date: dinner, amount: 9000, category: "Intervention income", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: UUID())
        #expect(ScheduleC.report(entries: [job], year: 2026, calendar: zone("America/New_York")).grossReceipts == 9000)
    }
}

@Suite struct AuditWordingTests {
    /// Months and days are named in the calendar's own zone. One of these two zones is always on a different day from
    /// wherever the test runs, so text made in the device's zone fails on any machine.
    @Test(arguments: ["Pacific/Honolulu", "Pacific/Kiritimati"]) func datesAreNamedInTheCalendarsZone(id: String) {
        let calendar = zone(id), first = d(2027, 1, 1, 0, in: calendar), last = d(2027, 1, 31, 23, in: calendar)
        #expect(calendar.text(first, .dateTime.month(.wide)) == calendar.text(last, .dateTime.month(.wide)))
        #expect(calendar.text(first, .dateTime.month(.wide)) != calendar.text(d(2026, 12, 31, 23, in: calendar), .dateTime.month(.wide)))
        let january = calendar.text(d(2027, 1, 15, in: calendar), .dateTime.month(.wide))
        let coverage = PlanCoverage(nextMonth: first, needed: 500, covered: 100, planned: 600)
        #expect(coverage.headline(now: d(2027, 1, 20, in: calendar), calendar: calendar) == "You’ve received \(100.0.money) of the \(600.0.money) \(january) needs.")
        let due = ReminderSchedule.plan(bills: [(name: "Rent", dueDay: 1, amount: 900, paidThisMonth: false)], leftToAssign: 0, nextTaxDue: nil, includeBills: true, includeNet: false, includeTaxes: false,
                                        now: d(2026, 12, 20, in: calendar), calendar: calendar).first
        #expect(due?.title == "Rent is due \(calendar.text(d(2027, 1, 1, in: calendar), .dateTime.weekday(.wide)))")
    }
}

@Suite struct AuditBankAccountTests {
    @Test func anAccountIsGoneOnlyWithItsBankOrWhenTheBankSaysSo() {
        let owners = ["checking": "chase", "card": "chase", "loan": "credit-union"]
        #expect(BankLinks.liveAccounts(listed: [("chase", ["checking"], false)], owners: owners) == ["checking", "card"])      // a short list
        #expect(BankLinks.liveAccounts(listed: [("chase", ["checking"], true)], owners: owners) == ["checking"])               // the bank's own full list
        #expect(BankLinks.liveAccounts(listed: [], owners: owners).isEmpty)
        #expect(BankLinks.liveAccounts(listed: [("new", ["x"], false)], owners: owners) == ["x"])
    }
}

@Suite struct AuditPriceAndTaxYearTests {
    private func charges(_ amounts: [Double]) -> [LedgerEntry] {
        amounts.enumerated().map { LedgerEntry(date: utc.date(byAdding: .month, value: $0.offset, to: d(2026, 1, 5))!, amount: $0.element, category: "Home", isIncome: false, ledgerScope: "personal", incomeKind: nil, jobID: nil, title: "City Storage") }
    }
    private func expected(_ amounts: [Double]) -> Double? {
        let entries = charges(amounts), now = utc.date(byAdding: .day, value: 2, to: entries.last!.date)!
        guard let found = RecurringDetector.detect(entries: entries, now: now, calendar: utc).first else { return nil }
        let next = RecurringDetector.upcoming(recurring: [found], bills: [], now: now, until: utc.date(byAdding: .day, value: 40, to: now)!, calendar: utc)
        return next.first?.amount == found.monthlyCost ? found.monthlyCost : -1
    }
    @Test func aNewPriceIsWhatComesNext() {
        let nine = [Double](repeating: 150, count: 9)
        #expect(expected(nine) == 150)
        for months in 1...3 { #expect(expected(nine + [Double](repeating: 190, count: months)) == 190) }
        #expect(expected(nine + [120, 120]) == 120)                      // it went down, and stayed there
        #expect(expected([80, 140, 95, 130, 60, 110]) == 102.5)          // metered: what's typical
        #expect(expected(nine + [20]) == 150)                            // one odd month
    }
    @Test func lastYearsTaxCountsForOneYear() {
        #expect(EstimatedTax.priorTaxApplies(entered: 2025, plannerYear: 2026) && !EstimatedTax.priorTaxApplies(entered: 2025, plannerYear: 2027))
        #expect(EstimatedTax.priorTaxApplies(entered: 0, plannerYear: 2026) && !EstimatedTax.priorTaxApplies(entered: 0, plannerYear: 2027))
        #expect(EstimatedTax.priorTaxApplies(entered: 2026, plannerYear: 2027))
    }
}

@Suite struct AuditReceivedMoneyTests {
    private let plan = [PlanLine(name: "Rent", monthlyLimit: 3000, isFlexible: false, dueDay: 1), PlanLine(name: "Food", monthlyLimit: 1000, isFlexible: true)]
    /// $14,000 thirteen months ago, then $4,000 a month, all spent to a $4,000 plan: $10,000 is there on December 31 and on January 1.
    @Test func moneyFromLongAgoIsStillHere() {
        var entries = [rN(14_000, rD(2025, 12, 5))]
        for back in 0...12 {
            let start = rc.date(byAdding: .month, value: back, to: rD(2025, 12, 1))!
            if back > 0 { entries.append(rN(4000, start.addingTimeInterval(19 * 86_400))) }
            entries += [rS(3000, "Rent", start), rS(1000, "Food", start.addingTimeInterval(10 * 86_400))]
        }
        #expect(PlanFacts(plan: plan, entries: entries, now: rD(2026, 12, 31)).carry.money == 10_000)
        let january = PlanFacts(plan: plan, entries: entries, now: rD(2027, 1, 1))
        #expect(january.carry.money == 10_000 && january.funding?.awaitingPay == 0 && january.safe.safeToday > 0)
    }
    @Test func theWidgetCountsPayFromItsDay() {
        let now = rD(2026, 12, 5), later = FlexibleFunding(limit: 1000, awaitingPay: 0)
        let snapshot = WidgetSnapshot(entries: [], lines: plan, funding: FlexibleFunding(limit: 0, awaitingPay: 4000), laterFunding: [.init(day: 7, funding: later)], now: now, calendar: rc)
        #expect(snapshot.safeToSpend(at: rD(2026, 12, 6), calendar: rc)?.safeToday == 0)
        for day in [7, 8] { #expect((snapshot.safeToSpend(at: rD(2026, 12, day), calendar: rc)?.safeToday ?? 0) > 0) }
        // One saved by an earlier version has none.
        let old = try? JSONDecoder().decode(WidgetSnapshot.self, from: JSONEncoder().encode(WidgetSnapshot(entries: [], lines: plan, now: now, calendar: rc)))
        #expect(old?.laterFunding == nil && old != nil)
    }
    @Test func anImpossibleAmountDoesNotCrash() {
        for amount in [1e17, -1e17, .infinity, .nan] { #expect(PurchaseSplit.parts(amount: amount, category: "Food", stored: nil, scope: "personal").count == 1) }
        #expect(PurchaseSplit.cents(Double.largestMoney) == 1 << 52 && PurchaseSplit.cents(12.34) == 1234)
    }
    @Test func savedMonthsAreGregorian() { #expect(Calendar.books.identifier == .gregorian && Calendar.books.timeZone == Calendar.current.timeZone) }
}
