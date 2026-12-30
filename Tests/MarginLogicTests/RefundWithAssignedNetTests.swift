import Foundation
import Testing
@testable import MarginLogic

/// A $777.37 repair in October, more than the car fund's $333, paid from October's own $2,972 and refunded on December 10. Whether or not
/// October's Net was assigned, all of it comes back: cash on December 20 is $2,048.00.
@Suite(.serialized) struct RefundWithAssignedNetTests {

    private let plan = [PlanLine(name: "Rent", monthlyLimit: 1301, isFlexible: false, dueDay: 20),
                        PlanLine(name: "Food", monthlyLimit: 625, isFlexible: true),
                        PlanLine(name: "Fun", monthlyLimit: 250, isFlexible: true),
                        PlanLine(name: "Car fund", monthlyLimit: 333, isFlexible: false, isFund: true),
                        PlanLine(name: "Tax reserve", monthlyLimit: 266, isFlexible: false)]

    private func history(refunded: Bool) -> [LedgerEntry] {
        func garage(_ a: Double, _ d: Date) -> LedgerEntry { var e = rS(a, "Car fund", d); e.title = "GARAGE"; return e }
        var e: [LedgerEntry] = [
            rN(2972, rD(2026, 10, 1, 9)), garage(777.37, rD(2026, 10, 10)),
            rS(1301, "Rent", rD(2026, 10, 20)), rS(625, "Food", rD(2026, 10, 24)), rS(250, "Fun", rD(2026, 10, 24)),
            rN(3428, rD(2026, 11, 1, 9)), rS(1301, "Rent", rD(2026, 11, 20)), rS(625, "Food", rD(2026, 11, 24)), rS(250, "Fun", rD(2026, 11, 24)),
            rN(2945, rD(2026, 12, 1, 9)), rS(92.50, "Fun", rD(2026, 12, 7)), rS(187.50, "Food", rD(2026, 12, 16)), rS(1301, "Rent", rD(2026, 12, 20))]
        if refunded { e.append(garage(-777.37, rD(2026, 12, 10))) }
        return e
    }

    /// October's Net given its jobs, exactly as the plan says.
    private var octoberAssigned: [NetAssigned] {
        let when = rD(2026, 10, 2)
        return [NetAssigned(month: "2026-10", target: "Rent", kind: "bill", amount: 1301, date: when),
                NetAssigned(month: "2026-10", target: "Car fund", kind: "fund", amount: 333, date: when),
                NetAssigned(month: "2026-10", target: "Tax reserve", kind: "tax", amount: 266, date: when),
                NetAssigned(month: "2026-10", target: NetAllocator.flexibleName, kind: "flexible", amount: 875, date: when)]
    }

    /// Cash in the account on the 1st of the current month, plus this month's refunds of earlier purchases.
    private func cashToCount(_ e: [LedgerEntry], now: Date) -> Double {
        let start = rc.startOfMonth(for: now)
        var cash = 0.0
        for row in e where row.date < start { cash += row.isIncome ? row.amount : -row.amount }
        for row in e where row.date >= start && row.date < rc.endOfDay(for: now) && !row.isIncome && row.amount < 0 { cash -= row.amount }
        return (cash * 100).rounded() / 100
    }

    /// Nothing was paid some other way: the account, less what the plan has by then put in the car fund and the
    /// tax reserve, never goes below zero.
    private func lowestSpendable(_ e: [LedgerEntry]) -> Double {
        let pots: Set<String> = ["Car fund", "Tax reserve"]
        let rows = e.sorted(by: { ($0.date, $0.isIncome ? 0 : 1) < ($1.date, $1.isIncome ? 0 : 1) })
        var cash = 0.0, held = 0.0, low = Double.greatestFiniteMagnitude, month = rc.startOfMonth(for: rows[0].date)
        for row in rows {
            while rc.startOfMonth(for: row.date) >= month {
                held += 599; month = rc.date(byAdding: .month, value: 1, to: month)!
            }
            cash += row.isIncome ? row.amount : -row.amount
            if !row.isIncome && pots.contains(row.category) { held -= row.amount }
            low = Swift.min(low, cash - Swift.max(0, held))
        }
        return (low * 100).rounded() / 100
    }

    /// The history is tidy and the two readings agree until the refund lands.
    @Test func theHistoryIsTidyAndAgreedUntilTheRefund() {
        let refunded = history(refunded: true)
        #expect(lowestSpendable(refunded) >= -0.005, "never overdrawn; lowest spendable \(lowestSpendable(refunded))")
        #expect(abs(cashToCount(refunded, now: rD(2026, 12, 9)) - 1270.63) < 0.01)
        #expect(abs(cashToCount(refunded, now: rD(2026, 12, 20)) - 2048.00) < 0.01)

        // The day before the refund both readings are right, and equal.
        let day = rD(2026, 12, 9)
        let free = PlanFacts(plan: plan, entries: refunded, now: day)
        let jobs = PlanFacts(plan: plan, entries: refunded, assigned: octoberAssigned, now: day)
        #expect(abs(free.totalCash - 1270.63) < 0.01, "Net never assigned, Dec 9: \(free.totalCash)")
        #expect(abs(jobs.totalCash - 1270.63) < 0.01, "Net assigned in October, Dec 9: \(jobs.totalCash)")
    }

    /// Without Assign Net the refund is credited in full.
    @Test func withoutAssignNetTheRefundComesBackInFull() {
        let now = rD(2026, 12, 20), e = history(refunded: true)
        let f = PlanFacts(plan: plan, entries: e, now: now)
        #expect(abs(f.totalCash - 2048.00) < 0.01, "app \(f.totalCash), cash 2048.00")
    }

    /// The same thing on a plainer plan, to show it isn't about these particular numbers.
    /// Rent $1,200 (due the 20th), Food $600, Fun $200, Car fund $300, Tax reserve $250 = $2,550 a month, and
    /// $2,650 of Net on the 1st. A $500 repair in the first month, when the fund holds its $300, is refunded on
    /// December 10.
    @Test func aPlainerPlan() {
        let simple = [PlanLine(name: "Rent", monthlyLimit: 1200, isFlexible: false, dueDay: 20),
                      PlanLine(name: "Food", monthlyLimit: 600, isFlexible: true),
                      PlanLine(name: "Fun", monthlyLimit: 200, isFlexible: true),
                      PlanLine(name: "Car fund", monthlyLimit: 300, isFlexible: false, isFund: true),
                      PlanLine(name: "Tax reserve", monthlyLimit: 250, isFlexible: false)]
        func garage(_ a: Double, _ d: Date) -> LedgerEntry { var e = rS(a, "Car fund", d); e.title = "GARAGE"; return e }
        var e: [LedgerEntry] = [], assigned: [NetAssigned] = []
        for m in 10...12 {
            e.append(rN(2650, rD(2026, m, 1, 9)))
            e.append(rS(1200, "Rent", rD(2026, m, 20)))
            if m < 12 { e.append(rS(600, "Food", rD(2026, m, 24))); e.append(rS(200, "Fun", rD(2026, m, 24))) }
            let key = String(format: "2026-%02d", m), when = rD(2026, m, 2)
            assigned += [NetAssigned(month: key, target: "Rent", kind: "bill", amount: 1200, date: when),
                         NetAssigned(month: key, target: "Car fund", kind: "fund", amount: 300, date: when),
                         NetAssigned(month: key, target: "Tax reserve", kind: "tax", amount: 250, date: when),
                         NetAssigned(month: key, target: NetAllocator.flexibleName, kind: "flexible", amount: 800, date: when)]
        }
        e += [garage(500, rD(2026, 10, 10)), garage(-500, rD(2026, 12, 10))]
        let now = rD(2026, 12, 20), want = cashToCount(e, now: now)
        let free = PlanFacts(plan: simple, entries: e, now: now)
        let jobs = PlanFacts(plan: simple, entries: e, assigned: assigned, now: now)
        #expect(abs(free.totalCash - want) < 0.01, "Net never assigned: \(free.totalCash) vs \(want)")
        #expect(abs(jobs.totalCash - want) < 0.01, "Net assigned: \(jobs.totalCash) vs \(want)")
    }

    /// The same with October's Net given its jobs.
    @Test func withAssignNetTooItComesBackInFull() {
        let now = rD(2026, 12, 20), e = history(refunded: true)
        let f = PlanFacts(plan: plan, entries: e, assigned: octoberAssigned, now: now)
        #expect(abs(f.totalCash - 2048.00) < 0.01,
                "money + unspent + held is \(f.totalCash); the cash to count is 2048.00")
        // What the person actually sees.
        #expect(abs(f.carry.money - 1097.37) < 0.01, "carried money (Today's \"Net to assign\" and Forecast's carried-in) is \(f.carry.money), should be 1097.37")
        #expect(abs((f.forecast.first?.cumulative ?? 0) - 1267.37) < 0.01, "Forecast cumulative is \(f.forecast.first?.cumulative ?? 0), should be 1267.37")
    }
}
