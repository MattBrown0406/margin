import Foundation
import Testing
@testable import MarginLogic

@Suite struct OpeningBalancesTests {
    private let calendar = Calendar.books
    private func day(_ key: String) -> Date { TrackingStart.date(key)! }

    @Test func trackingStartsOnJanuaryFirstUntilOneIsSaved() {
        #expect(TrackingStart.day(nil, now: day("2027-06-10")) == "2027-01-01")
        #expect(TrackingStart.day("", now: day("2027-06-10")) == "2027-01-01")
        #expect(TrackingStart.day("2027-01-01", now: day("2028-02-01")) == "2027-01-01")
        #expect(TrackingStart.includes("2027-01-01", from: "2027-01-01") && !TrackingStart.includes("2026-12-31", from: "2027-01-01"))
        #expect(TrackingStart.dayBefore("2027-01-01").map { calendar.dayKey(for: $0) } == "2026-12-31")
    }
    @Test func aBalanceIsWorkedBackToTheStart() {
        let posted = [(date: "2026-12-31", amount: 75.0), (date: "2027-01-01", amount: 50.10), (date: "2027-01-03", amount: -1200.0)]
        #expect(OpeningMoney.balance(now: 4149.90, isDebt: false, posted: posted, start: "2027-01-01") == 3000)
        #expect(OpeningMoney.balance(now: 640, isDebt: true, posted: [(date: "2027-01-02", amount: 40)], start: "2027-01-01") == 600)
    }
    @Test func onlyWithEnoughHistory() {
        #expect(OpeningMoney.canWorkBack(to: "2027-01-01", earliest: nil, now: day("2027-01-20")))
        #expect(!OpeningMoney.canWorkBack(to: "2027-01-01", earliest: "2027-02-01", now: day("2027-06-01")))
        #expect(OpeningMoney.canWorkBack(to: "2027-01-01", earliest: "2026-12-20", now: day("2027-06-01")))
    }
    @Test func owedCardsComeOffAndItIsNeverBelowZero() {
        #expect(OpeningMoney.total([(3000, false), (600, true)]) == 2400)
        #expect(OpeningMoney.total([(300, false), (600, true)]) == 0)
    }
    @Test func startingMoneyIsNotPay() {
        let opening = LedgerEntry(date: day("2026-12-31"), amount: 3000, category: "Starting money", isIncome: true, ledgerScope: "personal", incomeKind: OpeningMoney.kind)
        #expect(opening.isOpening && !opening.isNet && !opening.isGross)
        #expect(CloseLedger.personal.movement(opening) == nil)
        #expect(SteadyPaycheck.plan(entries: [opening], chosenPaycheck: 0, buffer: 0, plannedMonthly: 0, forecast: [], now: day("2027-01-05")).monthsOfHistory == 0)
    }
    @Test func theYearAddsUp() {
        func row(_ key: String, _ amount: Double, _ category: String, _ scope: String, kind: String? = nil) -> LedgerEntry {
            LedgerEntry(date: day(key), amount: amount, category: category, isIncome: kind != nil, ledgerScope: scope, incomeKind: kind)
        }
        let year = YearSoFar([row("2026-12-31", 999, "Groceries", "personal"), row("2026-12-31", 3000, "Starting money", "personal", kind: "opening"), row("2027-01-01", 9000, "Interventions", "business", kind: "gross"),
                              row("2027-01-02", 5000, "Owner transfer", "personal", kind: "net"), row("2027-01-01", 80, "Groceries", "personal"), row("2027-12-31", -20, "Groceries", "personal"),
                              row("2027-12-31", 100, "Fuel", "personal"), row("2027-03-01", 400, "Travel", "business"), row("2028-01-01", 50, "Fuel", "personal")], year: 2027)
        #expect(year.earned == 9000 && year.paidYourself == 5000 && year.businessCosts == 400 && year.personalSpending == 160)
        #expect(year.personal.map(\.name) == ["Fuel", "Groceries"] && year.personal.last?.amount == 60)
    }
}
