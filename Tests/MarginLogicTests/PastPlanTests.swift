import Foundation
import Testing
@testable import MarginLogic

/// An edit to the plan counts from the month it's made in.
@Suite struct PastPlanTests {
    private let now = rD(2026, 12, 30)
    private func line(_ name: String, _ limit: Double, flexible: Bool = false, fund: Bool = false, was old: Double? = nil, through: String = "2026-11") -> PlanLine {
        var line = PlanLine(name: name, monthlyLimit: limit, isFlexible: flexible, isFund: fund)
        if let old { line.past = [PastPlan(through: through, line: line, limit: old)] }
        return line
    }
    /// $6,000 of Net a month for three years, a $5,000 plan, all of it spent and recorded.
    private var entries: [LedgerEntry] {
        (1...36).flatMap { back -> [LedgerEntry] in
            let month = rc.date(byAdding: .month, value: -back, to: rD(2026, 12, 2))!
            return [rN(6000, month), rS(3000, "Rent", month.addingTimeInterval(86_400)), rS(2000, "Food", month.addingTimeInterval(5 * 86_400))]
        }
    }
    private func carry(_ plan: [PlanLine], removed: [PlanLine] = [], entries: [LedgerEntry]? = nil) -> NetCarry.Carry {
        let entries = entries ?? self.entries
        return NetCarry.carry(nets: entries.filter(\.isNet).map { ($0.date, $0.amount) }, entries: entries, lines: plan, removed: removed, assigned: [], taxLineName: "Tax reserve", now: now, calendar: rc)
    }

    @Test func editsTodayLeaveEarlierMonthsAlone() {
        let before = carry([line("Rent", 3000), line("Food", 2000, flexible: true)])
        #expect(before.money == 36_000)
        #expect(carry([line("Rent", 3000), line("Food", 3000, flexible: true, was: 2000)]) == before)
        #expect(carry([line("Rent", 3000), line("Food", 500, flexible: true, was: 2000)]) == before)
        let fund = carry([line("Rent", 3000), line("Food", 2000, flexible: true), line("Car", 1000, fund: true, was: 0)])
        #expect(fund.money == 36_000 && (fund.held["Car"] ?? 0) == 0)
    }

    /// Payments nobody recorded were most likely made: deleting the line doesn't bring the money back.
    @Test func deletedLinesStayInTheMonthsTheyWereIn() {
        let pay = (1...36).flatMap { back -> [LedgerEntry] in
            let month = rc.date(byAdding: .month, value: -back, to: rD(2026, 12, 2))!
            return [rN(5400, month), rS(3000, "Rent", month), rS(2000, "Food", month)]
        }
        let plan = [line("Rent", 3000), line("Food", 2000, flexible: true)]
        #expect(carry(plan + [line("Loan", 400)], entries: pay).money == 0)
        #expect(carry(plan, removed: [line("Loan", 0, was: 400)], entries: pay).money == 0)
        // Only for as long as it was there, and not if the name is a line again.
        #expect(carry(plan, removed: [line("Loan", 0, was: 400, through: "2026-09")], entries: pay).money == 800)
        #expect(carry(plan + [line("Loan", 400)], removed: [line("Loan", 0, was: 400)], entries: pay).money == 0)
    }

    @Test func aBillRaisedForNextMonthAndPaidEarlyIsPaid() {
        var rent = PlanLine(name: "Rent", monthlyLimit: 1100, isFlexible: false, dueDay: 1)
        rent.past = [PastPlan(through: "2026-11", line: rent, limit: 1000)]
        let entries = [rN(5000, rD(2026, 11, 2)), rS(1000, "Rent", rD(2026, 11, 3)), rS(1100, "Rent", rD(2026, 11, 29))]
        let c = carry([rent], entries: entries)
        #expect(c.paidAhead == ["Rent": 1100]); #expect(c.money == 2900)
    }

    @Test func aBillThatBecameAFundStartsWithItsBalance() {
        var car = line("Car", 400, fund: true); car.past = [PastPlan(through: "2026-11", line: line("Car", 400))]
        let c = carry([line("Rent", 3000), line("Food", 2000, flexible: true), car])
        #expect((c.held["Car"] ?? 0) == 0); #expect(c.money == 36 * 600)
    }

    @Test func plansAddUpMonthByMonth() {
        var food = line("Food", 900, flexible: true, was: 700, through: "2026-08")
        food.past = PastPlan.adding([PastPlan(through: "2026-05", line: line("Dining", 100)), PastPlan(through: "2026-10", line: line("Dining", 250))], to: food)
        #expect(["2026-04", "2026-05", "2026-06", "2026-08", "2026-09", "2026-10", "2026-11"].map { food.planned(in: $0).monthlyLimit } == [800, 800, 950, 950, 1150, 1150, 900])
        #expect(food.planned(in: "2026-05").isFlexible)
    }
}
