import Foundation
import Testing
@testable import MarginLogic

/// A bill that comes to more than its line takes the rest of the plan's money with it: Safe to Spend, Afford and coverage all say so.
@Suite struct OverPlanTests {

    private let plan = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 1),
                        PlanLine(name: "Car repairs", monthlyLimit: 100, isFlexible: false),
                        PlanLine(name: "Food", monthlyLimit: 500, isFlexible: true)]

    /// December on its own: $1,600 in, $1,600 out, so the account is at zero.
    @Test func anEmptyAccountOffersNothing() {
        let e = [rN(1600, rD(2026, 12, 1)), rS(1000, "Rent", rD(2026, 12, 2)), rS(600, "Car repairs", rD(2026, 12, 3))]
        let f = PlanFacts(plan: plan, entries: e, now: rD(2026, 12, 5))
        let cash = e.reduce(0.0) { $0 + ($1.isIncome ? $1.amount : -$1.amount) }
        #expect(abs(cash) < 0.05)                               // the account really is empty
        #expect(f.spokenFor.now > 499)
        #expect(f.safe.flexibleHere < 0.05)
        #expect(f.safe.safeToday < 0.05)
        #expect(f.safe.beyondPlan > 499 && f.safe.awaitingPay == 0)
        // Plan coverage says the whole month is covered, and the forecast's own cumulative says 0 to spare.
        #expect(abs((f.forecast.first?.stillNeeded ?? 0) - 500) < 0.05)
    }

    /// The verdict follows Safe to Spend, so it says yes to a $400 purchase against an empty account.
    @Test func canIAffordItSaysYes() {
        let e = [rN(1600, rD(2026, 12, 1)), rS(1000, "Rent", rD(2026, 12, 2)), rS(600, "Car repairs", rD(2026, 12, 3))]
        let f = PlanFacts(plan: plan, entries: e, now: rD(2026, 12, 5))
        let verdict = f.afford(400, rD(2026, 12, 1))
        #expect(verdict.level == .notYet)
    }

    /// The same with three ordinary months behind it, so nothing rests on it being the first month.
    @Test func withHistoryBehindIt() {
        var e: [LedgerEntry] = []
        for m in 9...11 { e += [rN(1600, rD(2026, m, 1)), rS(1000, "Rent", rD(2026, m, 2)), rS(100, "Car repairs", rD(2026, m, 3)), rS(500, "Food", rD(2026, m, 20))] }
        e += [rN(1600, rD(2026, 12, 1)), rS(1000, "Rent", rD(2026, 12, 2)), rS(600, "Car repairs", rD(2026, 12, 3))]
        let f = PlanFacts(plan: plan, entries: e, now: rD(2026, 12, 9))
        let cash = e.reduce(0.0) { $0 + ($1.isIncome ? $1.amount : -$1.amount) }
        #expect(abs(cash) < 0.05)
        #expect(f.safe.flexibleHere < 0.05)
    }

    /// A metered bill, which is what most people have: utilities planned at $150 come in at $420 in January.
    @Test func aColdMonthsPowerBill() {
        let plan = [PlanLine(name: "Rent", monthlyLimit: 1100, isFlexible: false, dueDay: 1),
                    PlanLine(name: "Utilities", monthlyLimit: 150, isFlexible: false, dueDay: 12),
                    PlanLine(name: "Groceries", monthlyLimit: 450, isFlexible: true)]
        var e: [LedgerEntry] = []
        for m in 10...11 { e += [rN(1700, rD(2026, m, 2)), rS(1100, "Rent", rD(2026, m, 1)), rS(150, "Utilities", rD(2026, m, 12)), rS(450, "Groceries", rD(2026, m, 20))] }
        e += [rN(1700, rD(2026, 12, 2)), rS(1100, "Rent", rD(2026, 12, 1)), rS(420, "Utilities", rD(2026, 12, 12)), rS(180, "Groceries", rD(2026, 12, 14))]
        let f = PlanFacts(plan: plan, entries: e, now: rD(2026, 12, 15))
        // Cash: 5,100 received, 5,100 spent → the account is empty. Groceries still has $270 of its line unspent.
        let cash = e.reduce(0.0) { $0 + ($1.isIncome ? $1.amount : -$1.amount) }
        #expect(abs(cash) < 0.05)
        #expect(f.safe.flexibleHere <= cash + 0.05)
    }
}
