import Foundation
import Testing
@testable import MarginLogic

// Histories that leave nothing to guess at, where every figure must match the cash to the cent.
//
// A person who pays every bill, stays inside every flexible line, and whose pay always arrives before it is
// spent leaves nothing for Stabilis to guess at. `carry` describes the start of the current month, so
//     money + unspent + everything held  ==  the cash that was there on the 1st, plus this month's refunds.
// Every figure below is built only from those histories, then one extra purchase (and its later full refund)
// is added, which changes nothing about the cash on hand once it is back.

private struct Rng: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

struct TidyCase {
    var plan: [PlanLine]
    var entries: [LedgerEntry]
    var now: Date
    /// Cash on the first of the current month, plus refunds recorded in it since.
    var oracle: Double {
        let start = rc.startOfMonth(for: now)
        var cash = 0.0
        for row in entries where row.date < start { cash += row.isIncome ? row.amount : -row.amount }
        for row in entries where row.date >= start && row.date < rc.endOfDay(for: now) && !row.isIncome && row.amount < 0 { cash -= row.amount }
        return (cash * 100).rounded() / 100
    }
    func describe() -> String {
        var out = "NOW \(rc.dayKey(for: now))  oracle \(oracle)\n"
        for p in plan { out += "  PLAN \(p.name) = \(p.monthlyLimit) flex=\(p.isFlexible) fund=\(p.isFund) due=\(p.dueDay ?? 0)\n" }
        for row in entries.sorted(by: { $0.date < $1.date }) {
            out += "  \(rc.dayKey(for: row.date))  \(row.isIncome ? "NET" : row.category)  \(row.amount)\n"
        }
        return out
    }
}

@Suite struct ExactCashTests {

    /// Builds one tidy month-by-month history. Nothing is overspent and nothing is unrecorded.
    private func make(_ r: inout Rng, extra: (amount: Double, line: String, buy: Date, refund: Date)? = nil) -> TidyCase {
        func roll(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &r)) }
        let rentAmount = roll(800...2000), foodAmount = roll(400...1000), carAmount = roll(100...500), taxAmount = roll(100...600)
        let dueDay = Int(roll(2...27))
        let plan = [PlanLine(name: "Rent", monthlyLimit: rentAmount, isFlexible: false, dueDay: dueDay),
                    PlanLine(name: "Food", monthlyLimit: foodAmount, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: carAmount, isFlexible: false, isFund: true),
                    PlanLine(name: "Tax reserve", monthlyLimit: taxAmount, isFlexible: false)]
        let planned = plan.reduce(0) { $0 + $1.monthlyLimit }
        let months = Int(roll(2...5))
        let now = rD(2026, 12, Int(roll(6...27)))
        var e: [LedgerEntry] = []
        for back in stride(from: months, through: 1, by: -1) {
            let start = rc.date(byAdding: .month, value: -back, to: rc.startOfMonth(for: now))!
            let days = rc.range(of: .day, in: .month, for: start)!.count
            // Pay on the 1st, always at least the whole plan, never in the last five days.
            e.append(rN(planned + roll(0...600), rc.date(byAdding: .day, value: 0, to: start)!.addingTimeInterval(12 * 3600)))
            e.append(rS(rentAmount, "Rent", rc.date(byAdding: .day, value: min(dueDay, days) - 1, to: start)!.addingTimeInterval(12 * 3600)))
            // Spends the whole everyday line, so no leftover is left for Stabilis to drop by design.
            e.append(rS(foodAmount, "Food", rc.date(byAdding: .day, value: min(days, 28) - 1, to: start)!.addingTimeInterval(12 * 3600)))
        }
        _ = planned
        e.append(rN(plan.reduce(0) { $0 + $1.monthlyLimit }, rc.startOfMonth(for: now).addingTimeInterval(12 * 3600)))
        if let extra { e += [rS(extra.amount, extra.line, extra.buy), rS(-extra.amount, extra.line, extra.refund)] }
        return TidyCase(plan: plan, entries: e, now: now)
    }

    /// The tidy history on its own: Stabilis should land exactly on the oracle.
    @Test func tidyHistoriesAreExact() {
        var bad = 0, worst = 0.0, shown = 0
        for round in 0..<4000 {
            var r = Rng(s: 0x10ACE &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1)
            let c = make(&r)
            let f = PlanFacts(plan: c.plan, entries: c.entries, now: c.now)
            let gap = f.totalCash - c.oracle
            if abs(gap) > 0.05 {
                bad += 1; worst = max(worst, abs(gap))
                if shown < 3 { shown += 1; print("MISMATCH gap \(gap) app \(f.totalCash)\n\(c.describe())") }
            }
        }
        print("tidy: \(bad) of 4000 off, worst \(worst)")
        #expect(bad == 0)
    }

    /// The same history with one extra purchase on a flexible line, refunded in the current month.
    /// Only rounds whose plain history Stabilis already gets exactly right, so nothing by design is in the way.
    @Test func anExtraPurchaseRefundedThisMonthIsExact() {
        var bad = 0, worst = 0.0, shown = 0, considered = 0, buyOff = 0
        for round in 0..<4000 {
            var r = Rng(s: 0x10ACE &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1)
            let plain = make(&r)
            // Buy it in the last finished month, a day after that month's food, and get it back this month.
            guard let lastMonth = rc.date(byAdding: .month, value: -1, to: rc.startOfMonth(for: plain.now)) else { continue }
            let buy = rc.date(byAdding: .day, value: 28, to: lastMonth)!.addingTimeInterval(12 * 3600)
            let refund = rc.date(byAdding: .day, value: 2, to: rc.startOfMonth(for: plain.now))!.addingTimeInterval(12 * 3600)
            guard refund < rc.endOfDay(for: plain.now) else { continue }
            var r2 = Rng(s: 0x10ACE &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1)
            let amount = 400.0
            let c = make(&r2, extra: (amount, "Food", buy, refund))
            // Only histories whose cash never goes below zero, so nothing was "paid some other way".
            var cash = 0.0, ok = true
            for row in c.entries.sorted(by: { ($0.date, $0.isIncome ? 0 : 1) < ($1.date, $1.isIncome ? 0 : 1) }) {
                cash += row.isIncome ? row.amount : -row.amount
                if cash < -0.005 { ok = false; break }
            }
            guard ok else { continue }
            let plainFacts = PlanFacts(plan: plain.plan, entries: plain.entries, now: plain.now)
            guard abs(plainFacts.totalCash - plain.oracle) < 0.05 else { continue }
            considered += 1
            // The purchase on its own, never refunded: cash really is 400 lower, so Stabilis should be too.
            var r3 = Rng(s: 0x10ACE &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1)
            let justBought = make(&r3, extra: (amount, "Food", buy, refund))
            let onlyBuy = TidyCase(plan: justBought.plan, entries: justBought.entries.filter { !($0.amount < 0 && !$0.isIncome) }, now: justBought.now)
            let boughtFacts = PlanFacts(plan: onlyBuy.plan, entries: onlyBuy.entries, now: onlyBuy.now)
            if abs(boughtFacts.totalCash - onlyBuy.oracle) > 0.05 { buyOff += 1 }

            let f = PlanFacts(plan: c.plan, entries: c.entries, now: c.now)
            let gap = f.totalCash - c.oracle
            if abs(gap) > 0.05 {
                bad += 1; worst = max(worst, abs(gap))
                if shown < 3 { shown += 1; print("MISMATCH gap \(gap) app \(f.totalCash)\n\(c.describe())") }
            }
        }
        print("extra+refund: \(bad) of \(considered) off, worst \(worst); purchase-only off in \(buyOff)")
        #expect(bad == 0)
    }
}
