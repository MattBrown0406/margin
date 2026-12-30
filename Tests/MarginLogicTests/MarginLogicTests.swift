import Foundation
import Testing
@testable import MarginLogic

private let calendar: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
private func day(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date { calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h))! }
private func spend(_ amount: Double, _ category: String, _ date: Date, scope: String = "personal", job: UUID? = nil) -> LedgerEntry {
    LedgerEntry(date: date, amount: amount, category: category, isIncome: false, ledgerScope: scope, jobID: job)
}
private func gross(_ amount: Double, _ date: Date, job: UUID, title: String = "Job") -> LedgerEntry {
    LedgerEntry(date: date, amount: amount, category: "Intervention income", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: job, title: title)
}
private func net(_ amount: Double, _ date: Date, job: UUID? = nil) -> LedgerEntry {
    LedgerEntry(date: date, amount: amount, category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net", jobID: job)
}
private let lines = [PlanLine(name: "Groceries", monthlyLimit: 600, isFlexible: true), PlanLine(name: "Fun", monthlyLimit: 300, isFlexible: true),
                     PlanLine(name: "Mortgage", monthlyLimit: 2000, isFlexible: false)]

@Suite struct MoneyInputTests {
    @Test(arguments: [("12.50", "en_US", 12.5), ("$1,234.56", "en_US", 1234.56), ("1,234", "en_US", 1234), ("12,50", "de_DE", 12.5),
                      ("1.234,56", "de_DE", 1234.56), ("1.234", "de_DE", 1234), ("12.50", "fr_FR", 12.5), ("1 234,56", "fr_FR", 1234.56)])
    func parses(text: String, locale: String, expected: Double) { #expect(Double(moneyInput: text, locale: Locale(identifier: locale)) == expected) }

    @Test(arguments: ["", "abc", "-5", "0", "0.004", "−3", "Invoice #1042 $750.00", "3 for $10", "1e3", "50¢", "1 2", "1.234,5.6",
                      "5k", "50 cents", "Invoice 1042", "0,001", String(repeating: "9", count: 307)])
    func rejects(text: String) { #expect(Double(moneyInput: text, locale: Locale(identifier: "en_US")) == nil) }

    @Test(arguments: [("1.005", 1.01), ("USD 40", 40.0), (".50", 0.5), ("1'234.50", 1234.5), ("$ 1,234,567", 1234567), ("€12", 12)])
    func acceptsCurrencyDecorations(text: String, expected: Double) { #expect(Double(moneyInput: text, locale: Locale(identifier: "en_US")) == expected) }
}

@Suite struct SafeToSpendTests {
    // Sept 2026 has 30 days; on the 21st there are 10 days left.
    let now = day(2026, 9, 21)

    @Test func spendingTodayDrawsDownTheAllowanceDollarForDollar() {
        let entries = [spend(400, "Groceries", day(2026, 9, 5)), spend(30, "Fun", now), spend(999, "Mortgage", day(2026, 9, 2)), spend(500, "Groceries", day(2026, 8, 30))]
        let safe = SafeToSpend.compute(entries: entries, lines: lines, now: now, calendar: calendar)
        #expect(safe.daysLeft == 10)
        #expect(safe.dailyAllowance == 50)      // (900 - 400) / 10
        #expect(safe.safeToday == 20)           // 50 - 30
        #expect(safe.flexibleLeft == 470)
    }

    @Test func aRefundTodayNeverShowsMoreThanIsLeft() {
        // $1,000 spent of a $900 limit, then a $200 refund today: $100 left, so safe today can't be $200.
        let safe = SafeToSpend.compute(entries: [spend(1000, "Groceries", day(2026, 9, 5)), spend(-200, "Groceries", now)], lines: lines, now: now, calendar: calendar)
        #expect(safe.flexibleLeft == 100)
        #expect(safe.safeToday == 100)
    }

    @Test func businessSpendingNeverCounts() {
        let safe = SafeToSpend.compute(entries: [spend(800, "Groceries", now, scope: "business")], lines: lines, now: now, calendar: calendar)
        #expect(safe.safeToday == 90)
    }

    @Test func widgetSnapshotRollsOverAtMidnightAndExpiresAtMonthEnd() {
        let snapshot = WidgetSnapshot(entries: [spend(400, "Groceries", day(2026, 9, 5)), spend(30, "Fun", now)], lines: lines, now: now, calendar: calendar)
        #expect(snapshot.safeToSpend(at: now, calendar: calendar)?.safeToday == 20)
        let tomorrow = snapshot.safeToSpend(at: day(2026, 9, 22, 8), calendar: calendar)
        #expect(tomorrow?.spentToday == 0)
        #expect(tomorrow?.dailyAllowance == 470.0 / 9)
        #expect(snapshot.safeToSpend(at: day(2026, 10, 1), calendar: calendar) == nil)
        #expect(snapshot.safeToSpend(at: day(2026, 9, 20), calendar: calendar) == nil)
    }

    @Test func widgetSnapshotKeepsTheRealOverspend() {
        // $1,200 spent of a $900 limit: flexibleLeft stops at 0, but the snapshot must carry the real $1,200.
        let snapshot = WidgetSnapshot(entries: [spend(1200, "Groceries", day(2026, 9, 5)), spend(25, "Fun", now)], lines: lines, now: now, calendar: calendar)
        #expect(snapshot.spentBeforeToday == 1200)
        #expect(snapshot.spentToday == 25)
        #expect(snapshot.safeToSpend(at: now, calendar: calendar)?.dailyAllowance == 0)
    }
}

@Suite struct ForecastTests {
    @Test func scheduledTransfersAreExpectedUntilTheirLocalDayArrives() {
        let entries = [net(100, day(2026, 9, 10, 18)), net(900, day(2026, 9, 11)), net(250, day(2026, 10, 1))]
        let forecast = CashFlowForecast.months(entries: entries, booked: [], plannedMonthly: 1000,
                                              now: day(2026, 9, 10), count: 2, calendar: calendar)
        #expect(forecast.map(\.inHand) == [100, 0])
        #expect(forecast.map(\.expectedNet) == [900, 250])
        #expect(forecast.map(\.gap) == [-900, -1000])      // scheduled isn't received
    }

    let now = day(2026, 10, 4)

    @Test func countsOnlyReceivedNetAndListsBookedAndOverdueJobsBesideIt() {
        let booked = [BookedJobInfo(id: UUID(), title: "Overdue", expectedDate: day(2026, 9, 20), expectedGross: 5000, expectedNet: 3000),
                      BookedJobInfo(id: UUID(), title: "Nov job", expectedDate: day(2026, 11, 10), expectedGross: 8000, expectedNet: 5000)]
        let months = CashFlowForecast.months(entries: [net(2000, day(2026, 10, 2)), net(9999, day(2026, 9, 2))], booked: booked, plannedMonthly: 4000, now: now, count: 3, calendar: calendar)
        #expect(months.count == 3)
        #expect(months[0].receivedNet == 2000)
        #expect(months[0].expectedNet == 3000)
        #expect(months[0].overdueJobs.map(\.title) == ["Overdue"])
        #expect(months.map(\.gap) == [-2000, -4000, -4000])
        #expect(months.map(\.stillNeeded) == [2000, 4000, 4000])
        #expect(months[2].cumulative == -10_000)
        #expect(months.map(\.cumulativeIfPaid) == [1000, 2000, -2000])      // the what-if beside it
        #expect(CashFlowForecast.firstUncovered(months)?.monthStart == day(2026, 10, 1, 0))
        #expect(CashFlowForecast.booked(months) == 8000)
    }

    @Test func lateNetCarriedInFundsTheCurrentMonthOnly() {
        // $8,000 landed Sep 28 for an $8,000 plan; it's Oct 4 and nothing else is booked.
        let months = CashFlowForecast.months(entries: [net(8000, day(2026, 9, 28))], booked: [], plannedMonthly: 8000, now: now, count: 2, carriedIn: 8000, calendar: calendar)
        #expect(months[0].gap == 0)
        #expect(!months[0].isRunningShort)
        #expect(months[1].carriedIn == 0)
        #expect(months[1].cumulative == -8000)
    }

    @Test func taxSetAsideFromGrossFundsTheTaxLineWithoutNet() {
        // Plan $8,000 including an $850 tax line. October: $2,551 set aside from a job's Gross (covers the line).
        // November: a booked $9,000 job would cover it too at a 28% set-aside rate, but its Gross hasn't arrived.
        let nov = BookedJobInfo(id: UUID(), title: "Nov", expectedDate: day(2026, 11, 10), expectedGross: 9000, expectedNet: 7150)
        var paid = BookedJobInfo(id: UUID(), title: "Paid, Net pending", expectedDate: day(2026, 10, 3), expectedGross: 9000, expectedNet: 1000)
        paid.grossReceived = true
        let months = CashFlowForecast.months(entries: [net(7150, day(2026, 10, 2))], booked: [nov, paid], plannedMonthly: 8000, now: now, count: 3,
                                             taxLine: 850, setAsideByMonth: ["2026-10": 2551], setAsideRate: 0.28, calendar: calendar)
        #expect(months[0].planned == 7150)       // capped at the tax line
        #expect(months[1].planned == 8000)
        #expect(months[1].cumulativeIfPaid - months[0].cumulativeIfPaid == 0)       // if it pays: 7,150 against 7,150
        #expect(months[2].planned == 8000)
        // A paid job's set-aside is already decided, so it adds nothing: a small line shows the cap isn't hiding it.
        let small = CashFlowForecast.months(entries: [], booked: [paid], plannedMonthly: 8000, now: now, count: 1, taxLine: 5000, setAsideRate: 0.28, calendar: calendar)
        #expect(small[0].planned == 8000)
    }

    @Test func longOverdueBookingsStopCounting() {
        let stale = BookedJobInfo(id: UUID(), title: "April", expectedDate: day(2026, 4, 10), expectedGross: 7000, expectedNet: 4500)
        let recent = BookedJobInfo(id: UUID(), title: "Sept", expectedDate: day(2026, 9, 15), expectedGross: 5000, expectedNet: 3000)
        let months = CashFlowForecast.months(entries: [], booked: [stale, recent], plannedMonthly: 0, now: now, count: 1, calendar: calendar)
        #expect(months[0].overdueJobs.map(\.title) == ["Sept"])
        #expect(months[0].expectedNet == 3000)
    }

    @Test func surplusCarriesIntoLaterMonthsBeforeWarningShort() {
        // October brings in $9,000 against a $4,000 plan; nothing booked for November.
        let months = CashFlowForecast.months(entries: [net(9000, day(2026, 10, 2))], booked: [], plannedMonthly: 4000, now: now, count: 3, calendar: calendar)
        #expect(months[1].gap == -4000)                  // nothing has arrived for November itself…
        #expect(months[1].isCovered && months[1].cumulative == 1000)     // …but October's surplus covers it.
        #expect(CashFlowForecast.firstUncovered(months)?.monthStart == day(2026, 12, 1, 0))
        #expect(months[2].stillNeeded == 3000)
    }

    @Test func recordedPaymentsMatchBookingsOnceAndRespectDismissals() {
        let paidByBank = UUID(), other = UUID(), claimed = UUID()
        let bend = BookedJobInfo(id: UUID(), title: "Bend intervention", expectedDate: day(2026, 10, 15), expectedGross: 7500, expectedNet: 4500)
        let eugene = BookedJobInfo(id: UUID(), title: "Eugene", expectedDate: day(2026, 10, 20), expectedGross: 6000, expectedNet: 3600)
        let entries = [gross(7400, day(2026, 10, 14), job: paidByBank, title: "BEND INTERVENTION"), gross(6000, day(2026, 10, 21), job: claimed),
                       gross(6100, day(2026, 12, 30), job: other)]
        let matches = CashFlowForecast.likelyPayments(for: [bend, eugene], entries: entries, claimed: [claimed], calendar: calendar)
        #expect(matches[bend.id]?.jobID == paidByBank)
        #expect(matches[eugene.id] == nil)                // its only candidate is claimed or out of range
        #expect(CashFlowForecast.unpaid([bend, eugene], entries: entries, claimed: [claimed], calendar: calendar).map(\.title) == ["Eugene"])
        var dismissed = bend; dismissed.ignoredPaymentIDs = [paidByBank]
        #expect(CashFlowForecast.likelyPayments(for: [dismissed], entries: entries, claimed: [], calendar: calendar).isEmpty)
    }

    @Test func aPreviousJobsPaymentNeverClosesANewBooking() {
        // A $7,500 job paid Sep 25; on Oct 4 a new $7,500 job is booked for Oct 20.
        let earlier = gross(7500, day(2026, 9, 25), job: UUID(), title: "Bend")
        let eugene = BookedJobInfo(id: UUID(), title: "Eugene", expectedDate: day(2026, 10, 20), expectedGross: 7500, expectedNet: 4500, bookedAt: day(2026, 10, 4))
        #expect(CashFlowForecast.likelyPayments(for: [eugene], entries: [earlier], claimed: [], calendar: calendar).isEmpty)
    }

    @Test func aPaymentAsLateAsTheOverdueGraceStillClosesTheBooking() {
        // Expected Aug 8, paid Oct 2 (55 days late); the booking still counts in October until matched.
        let job = UUID()
        let bend = BookedJobInfo(id: UUID(), title: "Bend", expectedDate: day(2026, 8, 8), expectedGross: 7500, expectedNet: 4500, bookedAt: day(2026, 7, 20))
        let paid = [gross(7500, day(2026, 10, 2), job: job, title: "Bend"), net(4500, day(2026, 10, 2), job: job)]
        #expect(CashFlowForecast.unpaid([bend], entries: paid, claimed: [], calendar: calendar).isEmpty)
        let months = CashFlowForecast.months(entries: paid, booked: CashFlowForecast.unpaid([bend], entries: paid, claimed: [], calendar: calendar),
                                             plannedMonthly: 5000, now: now, count: 1, calendar: calendar)
        #expect(months[0].gap == -500)
    }

    @Test func aStaleUnpaidBookingNeverTakesANewerJobsPayment() {
        // "Bend" A was expected Aug 1 and never paid; "Bend" B was expected Sep 25 and paid Sep 28.
        let job = UUID()
        let a = BookedJobInfo(id: UUID(), title: "Bend", expectedDate: day(2026, 8, 1), expectedGross: 7500, expectedNet: 4500, bookedAt: day(2026, 7, 1))
        let b = BookedJobInfo(id: UUID(), title: "Bend", expectedDate: day(2026, 9, 25), expectedGross: 7500, expectedNet: 4500, bookedAt: day(2026, 9, 1))
        let paid = [gross(7500, day(2026, 9, 28), job: job, title: "Bend"), net(4500, day(2026, 9, 29), job: job)]
        let matches = CashFlowForecast.likelyPayments(for: [a, b], entries: paid, claimed: [], calendar: calendar)
        #expect(matches[b.id]?.jobID == job)
        #expect(matches[a.id] == nil)
        let months = CashFlowForecast.months(entries: paid, booked: CashFlowForecast.unpaid([a, b], entries: paid, claimed: [], calendar: calendar),
                                             plannedMonthly: 0, now: now, count: 1, calendar: calendar)
        #expect(months[0].expectedNet == 0)   // A is past the grace period; B is paid
    }

    @Test func aSameTitleBookingBeatsAnAmountOnlyMatch() {
        let smith = BookedJobInfo(id: UUID(), title: "Smith", expectedDate: day(2026, 9, 28), expectedGross: 5000, expectedNet: 3000, bookedAt: day(2026, 9, 1))
        let jones = BookedJobInfo(id: UUID(), title: "Jones", expectedDate: day(2026, 11, 3), expectedGross: 5100, expectedNet: 3060, bookedAt: day(2026, 9, 1))
        let pay = UUID(), entries = [gross(5100, day(2026, 10, 5), job: pay, title: "Jones")]
        let matches = CashFlowForecast.likelyPayments(for: [smith, jones], entries: entries, claimed: [], calendar: calendar)
        #expect(matches[jones.id]?.jobID == pay)
        #expect(matches[smith.id] == nil)
    }

    @Test func aTrackedJobsOwnTransferNeverClosesTheNextBooking() {
        // October's Gross is recorded; its transfer was imported "Not linked". November's booking stays expected.
        let oct = BookedJobInfo(id: UUID(), title: "Bend", expectedDate: day(2026, 10, 1), expectedGross: 7500, expectedNet: 4500, bookedAt: day(2026, 9, 1))
        let nov = BookedJobInfo(id: UUID(), title: "Bend", expectedDate: day(2026, 11, 1), expectedGross: 7500, expectedNet: 4500, bookedAt: day(2026, 9, 1))
        let entries = [gross(7500, day(2026, 10, 1), job: UUID(), title: "Bend"), net(4500, day(2026, 10, 3), job: UUID())]
        let matches = CashFlowForecast.likelyPayments(for: [oct, nov], entries: entries, claimed: [], calendar: calendar)
        #expect(matches[oct.id]?.isGross == true)
        #expect(matches[nov.id] == nil)
        let paidOct = UUID()
        let afterConfirm = [gross(7500, day(2026, 10, 1), job: paidOct, title: "Bend"), net(4500, day(2026, 10, 3), job: UUID())]
        #expect(CashFlowForecast.likelyPayments(for: [nov], entries: afterConfirm, claimed: [paidOct], calendar: calendar).isEmpty)
    }

    @Test func netStaysExpectedUntilTheTransferAfterTheGrossArrives() {
        let bend = BookedJobInfo(id: UUID(), title: "Bend", expectedDate: day(2026, 10, 10), expectedGross: 7500, expectedNet: 4500, bookedAt: day(2026, 9, 1))
        let job = UUID()
        let grossOnly = [gross(7500, day(2026, 10, 3), job: job, title: "Bend")]
        let open = CashFlowForecast.months(entries: grossOnly, booked: CashFlowForecast.expectedNet(open: [bend], paid: [], entries: grossOnly, calendar: calendar),
                                           plannedMonthly: 4500, now: now, count: 1, calendar: calendar)
        #expect(open[0].gap == -4500 && open[0].expectedNet == 4500)      // Gross in, Net listed but not counted yet
        // The same once confirmed paid ("That's it"), until the linked transfer is recorded.
        #expect(CashFlowForecast.expectedNet(open: [], paid: [(bend, job)], entries: grossOnly, calendar: calendar).count == 1)
        let transferred = grossOnly + [net(4500, day(2026, 10, 4), job: job)]
        #expect(CashFlowForecast.expectedNet(open: [], paid: [(bend, job)], entries: transferred, calendar: calendar).isEmpty)
        #expect(CashFlowForecast.expectedNet(open: [bend], paid: [], entries: transferred, calendar: calendar).isEmpty)
    }

    @Test func anUnlinkedNetTransferCanCloseABooking() {
        // Only the personal account is connected: the $4,500 owner transfer arrives without a recorded Gross.
        let transfer = net(4500, day(2026, 10, 18), job: UUID())
        let bend = BookedJobInfo(id: UUID(), title: "Bend", expectedDate: day(2026, 10, 15), expectedGross: 7500, expectedNet: 4500, bookedAt: day(2026, 10, 1))
        #expect(CashFlowForecast.unpaid([bend], entries: [transfer], claimed: [], calendar: calendar).isEmpty)
        // A Net already linked to a recorded Gross is that job's transfer, not this booking's.
        let linkedJob = UUID()
        let linked = [gross(9000, day(2026, 9, 1), job: linkedJob), net(4500, day(2026, 10, 18), job: linkedJob)]
        #expect(CashFlowForecast.unpaid([bend], entries: linked, claimed: [], calendar: calendar).count == 1)
    }

    @Test func netRateComesFromJobsWithTransfers() {
        let a = UUID(), b = UUID()
        let entries = [gross(10000, day(2026, 8, 1), job: a), net(6000, day(2026, 8, 3), job: a), net(1000, day(2026, 8, 20), job: a), gross(5000, day(2026, 9, 1), job: b)]
        #expect(CashFlowForecast.historicalNetRate(entries: entries, now: now, calendar: calendar) == 0.7)
        #expect(CashFlowForecast.historicalNetRate(entries: [], now: now, calendar: calendar) == nil)
    }
}

@Suite struct JobProfitTests {
    @Test func yearToDateIncludesTheLastFractionOfASecondAndOnlyPostedJobActivity() {
        let midnight = day(2027, 1, 1, 0)
        let last = midnight.addingTimeInterval(-0.125)
        let job = UUID()
        let entries = [gross(500, last, job: job), gross(1000, midnight, job: UUID()),
                       spend(30, "Travel", last, scope: "business", job: job),
                       spend(80, "Travel", midnight, scope: "business", job: job)]
        let posted = entries.posted(through: day(2026, 12, 31), calendar: calendar)
        let jobs = JobProfit.summaries(entries: posted, year: 2026, calendar: calendar)
        #expect(jobs.count == 1)
        #expect(jobs.first?.profit == 470)
        #expect(ScheduleC.report(entries: posted, year: 2026, calendar: calendar).netProfit == 470)
        #expect(ScheduleC.report(entries: entries.posted(through: day(2026, 12, 30), calendar: calendar), year: 2026, calendar: calendar).grossReceipts == 0)
    }

    @Test func scheduledBillPaymentsAndRefundsCountOnTheirPostingDay() {
        let entries = [spend(400, "Rent", day(2026, 10, 31)), spend(100, "Rent", day(2026, 11, 12, 23)),
                       spend(-100, "Rent", day(2026, 11, 13, 0)), spend(30, "Rent", day(2026, 11, 12), scope: "business")]
        #expect(entries.personalSpendingThisMonth(through: day(2026, 11, 11), calendar: calendar).isEmpty)
        #expect(entries.personalSpendingThisMonth(through: day(2026, 11, 12), calendar: calendar)["Rent"] == 100)
        #expect(entries.personalSpendingThisMonth(through: day(2026, 11, 13), calendar: calendar)["Rent"] == 0)
    }

    @Test func aDayThatStartsAtOneEndsAtTheFollowingMidnight() throws {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = try #require(TimeZone(identifier: "America/Sao_Paulo"))
        let skippedMidnightDay = try #require(local.date(from: DateComponents(year: 2018, month: 11, day: 4, hour: 12)))
        let nextMidnight = try #require(local.date(from: DateComponents(year: 2018, month: 11, day: 5, hour: 0)))
        #expect(local.endOfDay(for: skippedMidnightDay) == nextMidnight)
    }

    @Test func profitCountsOnlyThatJobsBusinessExpensesIncludingRefunds() {
        let a = UUID(), b = UUID()
        let entries = [gross(7500, day(2026, 9, 1), job: a, title: "Bend"), spend(875, "Travel", day(2026, 8, 30), scope: "business", job: a),
                       spend(-75, "Travel", day(2026, 9, 3), scope: "business", job: a), spend(50, "Groceries", day(2026, 9, 2), job: a),
                       net(4000, day(2026, 9, 2), job: a), gross(5000, day(2026, 9, 10), job: b, title: "Eugene")]
        let jobs = JobProfit.summaries(entries: entries)
        #expect(jobs.map(\.title) == ["Eugene", "Bend"])
        #expect(jobs[1].expenses == 800)
        #expect(jobs[1].profit == 6700)
        #expect(jobs[1].transferred == 4000)
        let totals = JobProfit.totals(jobs)
        #expect(totals.profit == 11700)
        #expect(totals.averageProfit == 5850)
        #expect(totals.best?.title == "Bend")
    }

    @Test func scheduleCMapsCategoriesAndHalvesMeals() {
        let entries = [gross(20000, day(2026, 3, 1), job: UUID()), gross(9999, day(2025, 12, 31), job: UUID()),
                       spend(1000, "Travel", day(2026, 3, 2), scope: "business"), spend(400, "Lodging", day(2026, 3, 3), scope: "business"),
                       spend(200, "Meals", day(2026, 3, 3), scope: "business"), spend(300, "Software", day(2026, 4, 1), scope: "business"),
                       spend(500, "Groceries", day(2026, 4, 1))]
        let report = ScheduleC.report(entries: entries, year: 2026, calendar: calendar)
        #expect(report.grossReceipts == 20000)
        #expect(report.lines.map(\.line) == ["24a", "24b", "27b"])
        #expect(report.lines[0].amount == 1400)
        #expect(report.lines[1].amount == 100)
        #expect(report.totalExpenses == 1800)
        #expect(report.netProfit == 18200)
    }
}

@Suite struct AffordabilityTests {
    let now = day(2026, 10, 22)   // 10 days left in October
    var safe: SafeToSpend { safe() }
    func safe(received: Double = 4000) -> SafeToSpend {
        .make(limit: 900, spentBeforeToday: 400, spentToday: 0, funding: .of(flexible: 900, planned: 4000, inHand: received, unspent: 0, assigned: 0), now: now, calendar: calendar)
    }

    func forecast(received: Double = 4000, booked: [BookedJobInfo] = []) -> [ForecastMonth] {
        CashFlowForecast.months(entries: [net(received, day(2026, 10, 2))], booked: booked, plannedMonthly: 4000, now: now, count: 4, calendar: calendar)
    }

    @Test func smallPurchaseIsComfortable() {
        let v = Affordability.evaluate(amount: 100, in: now, now: now, safe: safe, forecast: forecast(), calendar: calendar)
        #expect(v.level == .comfortable)
        #expect(v.newDailyAllowance == 40)
    }

    @Test func neverComfortableWhileThisMonthsPlanIsUnfunded() {
        let none = Affordability.evaluate(amount: 100, in: now, now: now, safe: safe(received: 0), forecast: forecast(received: 0), calendar: calendar)
        #expect(none.level == .notYet)
        #expect(none.details.contains { $0.contains("waiting for pay") })
        // $200 of the plan is unfunded, so $300 of the $500 left is really here.
        let some = { (amount: Double) in Affordability.evaluate(amount: amount, in: now, now: now, safe: safe(received: 3800), forecast: forecast(received: 3800), calendar: calendar) }
        #expect(some(100).level == .tight)
        #expect(some(300).level == .tight)
        #expect(some(301).level == .notYet)
    }

    @Test func bookedButUnreceivedNetNeverMakesItAYes() {
        let booked = [BookedJobInfo(id: UUID(), title: "Late Oct", expectedDate: day(2026, 10, 28), expectedGross: 12000, expectedNet: 9000)]
        let v = Affordability.evaluate(amount: 100, in: now, now: now, safe: safe(received: 0), forecast: forecast(received: 0, booked: booked), calendar: calendar)
        #expect(v.level == .notYet)
        #expect(v.newDailyAllowance == nil && v.fitsInMonth == nil)
        #expect(v.details.last?.contains("Booked, not received yet") == true)      // said, but separately
        #expect(v.fitsIfBookedPays.map { calendar.isSameMonth($0, now) } == true)
    }

    @Test func notThisMonthNeverPointsBackAtThisMonth() {
        let overdue = BookedJobInfo(id: UUID(), title: "Late", expectedDate: day(2026, 9, 25), expectedGross: 5000, expectedNet: 3000)
        let v = Affordability.evaluate(amount: 700, in: now, now: now, safe: .make(limit: 900, spentBeforeToday: 400, spentToday: 0, now: now, calendar: calendar),
                                       forecast: forecast(booked: [overdue]), calendar: calendar)
        #expect(v.level == .notYet)
        #expect(v.fitsInMonth.map { !calendar.isSameMonth($0, now) } ?? true)
    }

    @Test func withoutAnyNetItSaysSoRatherThanJudging() {
        let plan = SafeToSpend.make(limit: 900, spentBeforeToday: 0, spentToday: 0, now: now, calendar: calendar)
        let small = Affordability.evaluate(amount: 5, in: now, now: now, safe: plan, forecast: forecast(received: 0), tracksPay: false, calendar: calendar)
        #expect(small.level == .tight && small.headline == "It fits your plan.")
        let later = Affordability.evaluate(amount: 5, in: day(2026, 12, 5), now: now, safe: plan, forecast: forecast(received: 0), tracksPay: false, calendar: calendar)
        #expect(later.level == .notYet && later.details[0].contains("No Net transfers"))
    }

    @Test func purchaseUsingMostOfTheMonthIsTight() {
        #expect(Affordability.evaluate(amount: 450, in: now, now: now, safe: safe, forecast: forecast(), calendar: calendar).level == .tight)
    }

    @Test func overspendIsTightOnlyWhenUnassignedIncomeCoversIt() {
        #expect(Affordability.evaluate(amount: 700, in: now, now: now, safe: safe, forecast: forecast(received: 4300), calendar: calendar).level == .tight)
        let v = Affordability.evaluate(amount: 700, in: now, now: now, safe: safe, forecast: forecast(), calendar: calendar)
        #expect(v.level == .notYet)
    }

    @Test func futurePurchaseNeedsReceivedMoneyOrSuggestsASetAside() {
        // $13,200 received covers October to December with $1,200 over.
        let booked = [BookedJobInfo(id: UUID(), title: "Nov", expectedDate: day(2026, 11, 5), expectedGross: 6000, expectedNet: 4000),
                      BookedJobInfo(id: UUID(), title: "Dec", expectedDate: day(2026, 12, 5), expectedGross: 9000, expectedNet: 6000)]
        let december = day(2026, 12, 15)
        let yes = Affordability.evaluate(amount: 800, in: december, now: now, safe: safe, forecast: forecast(received: 13_200), calendar: calendar)
        #expect(yes.level == .comfortable)      // 1,200 surplus ≥ 1.5 × 800
        #expect(yes.fitsInMonth.map { calendar.isSameMonth($0, december) } == true)
        // The same surplus from booked work isn't a yes, only a note. November has to be covered too.
        let ifPaid = Affordability.evaluate(amount: 1200, in: december, now: now, safe: safe, forecast: forecast(booked: booked), calendar: calendar)
        #expect(ifPaid.level == .notYet && ifPaid.fitsInMonth == nil)
        #expect(ifPaid.fitsIfBookedPays.map { calendar.isSameMonth($0, december) } == true)
        let decOnly = Affordability.evaluate(amount: 1200, in: december, now: now, safe: safe, forecast: forecast(booked: [booked[1]]), calendar: calendar)
        #expect(decOnly.level == .notYet && decOnly.fitsIfBookedPays == nil)
        let no = Affordability.evaluate(amount: 1200, in: december, now: now, safe: safe, forecast: forecast(), calendar: calendar)
        #expect(no.level == .notYet)
        // The plan needs $8,000 more pay by December; the set-aside is for the purchase, on top of that.
        #expect(no.suggestedMonthlySetAside == 1200 / 3.0)
        #expect(no.details.first?.contains("8,000") == true)
    }
}

private func acmeGross(_ a: Double, _ date: Date, _ job: UUID, _ title: String = "Acme") -> LedgerEntry {
    LedgerEntry(date: date, amount: a, category: "Intervention income", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: job, title: title)
}
private func acmeNet(_ a: Double, _ date: Date, _ job: UUID, _ title: String = "Acme") -> LedgerEntry {
    LedgerEntry(date: date, amount: a, category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net", jobID: job, title: title)
}

/// Regression tests for booking↔payment edge cases found by audit round 6.
@Suite struct BookingEdgeCaseTests {
    let now = day(2026, 10, 22)

    // 1. Net installments: first partial transfer erases the whole remaining expected Net.
    @Test func installmentDropsRemainingNet() {
        let booking = BookedJobInfo(id: UUID(), title: "Acme", expectedDate: day(2026, 10, 12), expectedGross: 10000, expectedNet: 6000, bookedAt: day(2026, 9, 1))
        let job = UUID()
        let entries = [acmeGross(10000, day(2026, 10, 10), job), acmeNet(1000, day(2026, 10, 15), job)]
        // open + matched
        let open = CashFlowForecast.expectedNet(open: [booking], paid: [], entries: entries, calendar: calendar)
        // confirmed paid
        let paid = CashFlowForecast.expectedNet(open: [], paid: [(booking, job)], entries: entries, calendar: calendar)
        let m = CashFlowForecast.months(entries: entries, booked: open, plannedMonthly: 6000, now: now, count: 1, calendar: calendar)
        #expect(paid == open)
        #expect(m[0].receivedNet + m[0].expectedNet == 6000)   // truth: 1000 in + 5000 still to transfer
    }

    // Round 7: the estimate is rarely exact; a transfer close to it finishes the job, a small first one doesn't.
    @Test func aTransferNearTheEstimateFinishesTheJobButAnInstalmentDoesNot() {
        let booking = BookedJobInfo(id: UUID(), title: "Acme", expectedDate: day(2026, 10, 12), expectedGross: 10000, expectedNet: 6000, bookedAt: day(2026, 9, 1))
        let job = UUID()
        let nearEstimate = [acmeGross(10000, day(2026, 10, 10), job), acmeNet(5000, day(2026, 10, 15), job)]
        #expect(CashFlowForecast.expectedNet(open: [], paid: [(booking, job)], entries: nearEstimate, calendar: calendar).isEmpty)
        let instalment = [acmeGross(10000, day(2026, 10, 10), job), acmeNet(1000, day(2026, 10, 15), job)]
        #expect(CashFlowForecast.expectedNet(open: [], paid: [(booking, job)], entries: instalment, calendar: calendar).first?.expectedNet == 5000)
    }

    @Test func aSettledBookingsPaymentNeverMatchesAnotherBooking() {
        let settledPayment = UUID()
        let next = BookedJobInfo(id: UUID(), title: "Acme", expectedDate: day(2026, 10, 20), expectedGross: 10000, expectedNet: 6000, bookedAt: day(2026, 10, 1))
        let entries = [acmeGross(10000, day(2026, 10, 18), settledPayment)]
        #expect(CashFlowForecast.expectedNet(open: [next], paid: [], entries: entries, alsoClaimed: [settledPayment], calendar: calendar).first?.expectedNet == 6000)
    }

    @Test func aConfirmedNetOnlyPaymentIsNeverReusedAsAnotherJobsTransfer() {
        // Booking A was confirmed paid by linking a Net with no Gross; booking B's Gross arrived and awaits its Net.
        let a = BookedJobInfo(id: UUID(), title: "Acme", expectedDate: day(2026, 10, 5), expectedGross: 10000, expectedNet: 6000, bookedAt: day(2026, 9, 1))
        let b = BookedJobInfo(id: UUID(), title: "Acme", expectedDate: day(2026, 10, 8), expectedGross: 10000, expectedNet: 6000, bookedAt: day(2026, 9, 1))
        let aPayment = UUID(), bJob = UUID()
        let entries = [acmeNet(6000, day(2026, 10, 9), aPayment), acmeGross(10000, day(2026, 10, 8), bJob)]
        #expect(CashFlowForecast.expectedNet(open: [], paid: [(a, aPayment), (b, bJob)], entries: entries, calendar: calendar).first?.expectedNet == 6000)
    }

    // 2. Gross tracker imports the Net transfer unlinked (BankSync default "Not linked").
    @Test func unlinkedNetAfterMatchedGrossDoubleCounts() {
        let booking = BookedJobInfo(id: UUID(), title: "Acme", expectedDate: day(2026, 10, 12), expectedGross: 10000, expectedNet: 6000, bookedAt: day(2026, 9, 1))
        let entries = [acmeGross(10000, day(2026, 10, 10), UUID()), acmeNet(6000, day(2026, 10, 15), UUID(), "ONLINE TRANSFER FROM CHK 1234")]
        let open = CashFlowForecast.expectedNet(open: [booking], paid: [], entries: entries, calendar: calendar)
        let m = CashFlowForecast.months(entries: entries, booked: open, plannedMonthly: 10000, now: now, count: 1, calendar: calendar)
        #expect(m[0].receivedNet + m[0].expectedNet == 6000)
    }

    // 3a. Recurring client, two bookings in a month: amount ignored among same-title matches.
    @Test func sameTitleIgnoresAmount() {
        let a = BookedJobInfo(id: UUID(), title: "Acme", expectedDate: day(2026, 10, 5), expectedGross: 5000, expectedNet: 3000, bookedAt: day(2026, 9, 1))
        let b = BookedJobInfo(id: UUID(), title: "Acme", expectedDate: day(2026, 10, 20), expectedGross: 3000, expectedNet: 1800, bookedAt: day(2026, 9, 1))
        let job = UUID()
        let entries = [acmeGross(3000, day(2026, 10, 6), job), acmeNet(1800, day(2026, 10, 8), job)]
        let likely = CashFlowForecast.likelyPayments(for: [a, b], entries: entries, claimed: [], calendar: calendar)
        let exp = CashFlowForecast.expectedNet(open: [a, b], paid: [], entries: entries, calendar: calendar)
        let m = CashFlowForecast.months(entries: entries, booked: exp, plannedMonthly: 0, now: now, count: 1, calendar: calendar)
        #expect(likely[b.id]?.jobID == job)
        #expect(m[0].receivedNet == 1800 && m[0].expectedNet == 3000)
    }

    // 3b. A's exact-amount Gross arrives late, closer to B's date.
    @Test func lateExactAmountGoesToOtherBooking() {
        let a = BookedJobInfo(id: UUID(), title: "Acme", expectedDate: day(2026, 10, 5), expectedGross: 5000, expectedNet: 3000, bookedAt: day(2026, 9, 1))
        let b = BookedJobInfo(id: UUID(), title: "Acme", expectedDate: day(2026, 10, 20), expectedGross: 3000, expectedNet: 1800, bookedAt: day(2026, 9, 1))
        let job = UUID()
        let likely = CashFlowForecast.likelyPayments(for: [a, b], entries: [acmeGross(5000, day(2026, 10, 14), job)], claimed: [], calendar: calendar)
        #expect(likely[a.id]?.jobID == job)
    }

    // 4. Future purchase drains surplus a later booked month needs.
    @Test func futurePurchaseCreatesLaterShortfall() {
        let nov = BookedJobInfo(id: UUID(), title: "Nov", expectedDate: day(2026, 11, 5), expectedGross: 13000, expectedNet: 9000)
        let dec = BookedJobInfo(id: UUID(), title: "Dec", expectedDate: day(2026, 12, 5), expectedGross: 2000, expectedNet: 1000)
        let f = CashFlowForecast.months(entries: [acmeNet(4000, day(2026, 10, 2), UUID())], booked: [nov, dec], plannedMonthly: 4000, now: now, count: 3, calendar: calendar)
        let safe = SafeToSpend.make(limit: 900, spentBeforeToday: 400, spentToday: 0, now: now, calendar: calendar)
        let v = Affordability.evaluate(amount: 3000, in: day(2026, 11, 15), now: now, safe: safe, forecast: f, calendar: calendar)
        #expect(v.level == .notYet && v.fitsIfBookedPays == nil)
        // The same from received money: $15,000 covers three months with $3,000 over, not the $7,000 November shows.
        let r = CashFlowForecast.months(entries: [acmeNet(15_000, day(2026, 10, 2), UUID())], booked: [], plannedMonthly: 4000, now: now, count: 3, calendar: calendar)
        #expect(r.map(\.cumulative) == [11_000, 7000, 3000])
        #expect(Affordability.evaluate(amount: 3500, in: day(2026, 11, 15), now: now, safe: safe, forecast: r, calendar: calendar).level == .notYet)
        #expect(Affordability.evaluate(amount: 3000, in: day(2026, 11, 15), now: now, safe: safe, forecast: r, calendar: calendar).level == .tight)
    }

    // 5. "Covered by <month>" for a purchase too big for this month must not create a later shortfall either.
    @Test func notThisMonthNeverSuggestsAMonthThatLeavesALaterOneShort() {
        let nov = BookedJobInfo(id: UUID(), title: "Nov", expectedDate: day(2026, 11, 5), expectedGross: 13000, expectedNet: 9000)
        let dec = BookedJobInfo(id: UUID(), title: "Dec", expectedDate: day(2026, 12, 5), expectedGross: 2000, expectedNet: 1000)
        // If everything booked pays: Oct 0, Nov 5,000, Dec 2,000, Jan −2,000 (already short without the purchase).
        let f = CashFlowForecast.months(entries: [acmeNet(4000, day(2026, 10, 2), UUID())], booked: [nov, dec], plannedMonthly: 4000, now: now, count: 4, calendar: calendar)
        let safe = SafeToSpend.make(limit: 900, spentBeforeToday: 400, spentToday: 0, now: now, calendar: calendar)
        let big = Affordability.evaluate(amount: 3000, in: now, now: now, safe: safe, forecast: f, calendar: calendar)
        #expect(big.level == .notYet)
        #expect(big.fitsIfBookedPays == nil)     // November alone has 5,000, but buying it then leaves December short
        let small = Affordability.evaluate(amount: 1500, in: now, now: now, safe: safe, forecast: f, calendar: calendar)
        #expect(small.level == .notYet && small.fitsInMonth == nil)
        #expect(small.fitsIfBookedPays.map { calendar.isSameMonth($0, day(2026, 11, 1)) } == true)
    }
}

@Suite struct AuditRound4Tests {
    // Received money left: Oct 8,500, Nov 4,500, Dec 500, Jan −3,500. Only 500 of October's surplus is free: the rest is what
    // already covers November and December. A booked job changes nothing.
    func forecast(now: Date) -> [ForecastMonth] {
        let nov = BookedJobInfo(id: UUID(), title: "Nov", expectedDate: day(2026, 11, 5), expectedGross: 7000, expectedNet: 4500)
        return CashFlowForecast.months(entries: [net(12_500, day(2026, 10, 2))], booked: [nov], plannedMonthly: 4000, now: now, count: 4, calendar: calendar)
    }

    @Test func unassignedIncomeOnlyCoversWhatLaterMonthsDontNeed() {
        let now = day(2026, 10, 4)
        let spentUp = SafeToSpend.make(limit: 900, spentBeforeToday: 900, spentToday: 0, now: now, calendar: calendar)
        #expect(Affordability.evaluate(amount: 1000, in: now, now: now, safe: spentUp, forecast: forecast(now: now), calendar: calendar).level == .notYet)
        #expect(Affordability.evaluate(amount: 400, in: now, now: now, safe: spentUp, forecast: forecast(now: now), calendar: calendar).level == .tight)
    }

    @Test func aLatePaidBookingsNetStillCountsAfterTheOriginalDatesGrace() {
        let booking = BookedJobInfo(id: UUID(), title: "Late payer", expectedDate: day(2026, 8, 8), expectedGross: 7500, expectedNet: 4500)
        let job = UUID(), entries = [gross(7500, day(2026, 10, 2), job: job, title: "Late payer")]
        let expected = CashFlowForecast.expectedNet(open: [], paid: [(booking, job)], entries: entries, calendar: calendar)
        #expect(expected.first?.expectedNet == 4500)
        let months = CashFlowForecast.months(entries: entries, booked: expected, plannedMonthly: 4000, now: day(2026, 10, 8), count: 2, calendar: calendar)
        #expect(months[0].expectedNet == 4500)    // Aug 8 is past the 60-day grace, but the Gross came Oct 2
    }
}
