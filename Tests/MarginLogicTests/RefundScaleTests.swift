import Foundation
import Testing
@testable import MarginLogic

// Refunds over random tidy histories.
//
// Each history is tidy: pay on the 1st covering the whole plan, every bill paid, every flexible line spent
// to the penny in finished months (so no leftover is dropped by design), cash never below zero. Only
// histories whose plain version the app already gets exactly right are counted, so nothing by design is in
// the way. Then one purchase and one refund are added, in every combination of buy month and refund month,
// on a flexible line, an unplanned line, a bill and a fund, full refunds and partial ones.

private struct RngS: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

private struct Case {
    var plan: [PlanLine]
    var entries: [LedgerEntry]
    var now: Date
    var cashAlwaysPositive: Bool {
        var cash = 0.0
        for row in entries.sorted(by: { ($0.date, $0.isIncome ? 0 : 1) < ($1.date, $1.isIncome ? 0 : 1) }) {
            cash += row.isIncome ? row.amount : -row.amount
            if cash < -0.005 { return false }
        }
        return true
    }
    /// Cash on the 1st of the current month, plus refunds in it of purchases made in an earlier month.
    func oracle(refundsOfEarlierMonths: Double) -> Double {
        let start = rc.startOfMonth(for: now)
        var cash = 0.0
        for row in entries where row.date < start { cash += row.isIncome ? row.amount : -row.amount }
        return ((cash + refundsOfEarlierMonths) * 100).rounded() / 100
    }
}

@Suite struct RefundScaleTests {

    private func tidy(_ r: inout RngS, months: Int, now: Date, extra: [LedgerEntry] = []) -> Case {
        func roll(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &r)) }
        let rent = roll(800...1800), food = roll(400...900), fun = roll(100...300), car = roll(100...400), tax = roll(0...400)
        let dueDay = Int(roll(2...26))
        let plan: [PlanLine] = [PlanLine(name: "Rent", monthlyLimit: rent, isFlexible: false, dueDay: dueDay),
                                PlanLine(name: "Food", monthlyLimit: food, isFlexible: true),
                                PlanLine(name: "Fun", monthlyLimit: fun, isFlexible: true),
                                PlanLine(name: "Car fund", monthlyLimit: car, isFlexible: false, isFund: true),
                                PlanLine(name: "Tax reserve", monthlyLimit: tax, isFlexible: false)]
        let planned = plan.reduce(0.0) { $0 + $1.monthlyLimit }
        var e: [LedgerEntry] = []
        for back in stride(from: months, through: 0, by: -1) {
            let start = rc.date(byAdding: .month, value: -back, to: rc.startOfMonth(for: now))!
            let days = rc.range(of: .day, in: .month, for: start)!.count
            let today = rc.component(.day, from: now)
            e.append(rN(planned + roll(150...800), start.addingTimeInterval(12 * 3600)))
            if back > 0 || min(dueDay, days) <= today {
                e.append(rS(rent, "Rent", rc.date(byAdding: .day, value: min(dueDay, days) - 1, to: start)!.addingTimeInterval(12 * 3600)))
            }
            for (name, limit) in [("Food", food), ("Fun", fun)] {
                let amount = back > 0 ? limit : (limit * Double(roll(20...70)) / 100 * 100).rounded() / 100
                guard amount > 0.005 else { continue }
                let day = back > 0 ? min(days, 24) : max(1, min(today, Int(roll(2...20))))
                e.append(rS(amount, name, rc.date(byAdding: .day, value: day - 1, to: start)!.addingTimeInterval(12 * 3600)))
            }
        }
        return Case(plan: plan, entries: e + extra, now: now)
    }

    @Test func refundsLandInTheRightPlace() {
        var cashOver = 0, cashUnder = 0, budgetHigh = 0, checked = 0
        var worstCashUnder = 0.0, worstBudget = 0.0, examples: [String] = []
        let nows = [rD(2026, 12, 11), rD(2026, 12, 22), rD(2026, 12, 31), rD(2027, 1, 3), rD(2027, 1, 17)]
        for round in 0..<2500 {
            var r = RngS(s: 0x5CA1E &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1)
            func roll(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &r)) }
            let now = nows[Int.random(in: 0..<nows.count, using: &r)]
            let months = Int(roll(2...4))

            var rb = r
            let base = tidy(&rb, months: months, now: now)
            guard base.cashAlwaysPositive else { continue }
            let baseFacts = PlanFacts(plan: base.plan, entries: base.entries, now: now)
            guard abs(baseFacts.totalCash - base.oracle(refundsOfEarlierMonths: 0)) < 0.05 else { continue }

            let backBuy = Int(roll(0...min(2, months)))
            let buyMonth = rc.date(byAdding: .month, value: -backBuy, to: rc.startOfMonth(for: now))!
            let buyDays = rc.range(of: .day, in: .month, for: buyMonth)!.count
            let lastBuyDay = backBuy == 0 ? max(1, rc.component(.day, from: now) - 1) : buyDays
            guard lastBuyDay >= 2 else { continue }
            let buyDay = min(lastBuyDay, Int(roll(2...27)))
            let buy = rc.date(byAdding: .day, value: buyDay - 1, to: buyMonth)!.addingTimeInterval(12 * 3600)
            let backRefund = Int(roll(0...backBuy))
            let refundMonth = rc.date(byAdding: .month, value: -backRefund, to: rc.startOfMonth(for: now))!
            let refundDays = rc.range(of: .day, in: .month, for: refundMonth)!.count
            let lastRefundDay = backRefund == 0 ? rc.component(.day, from: now) : refundDays
            var refundDay = min(lastRefundDay, Int(roll(2...28)))
            if backRefund == backBuy { refundDay = min(lastRefundDay, max(refundDay, buyDay)) }
            let refundDate = rc.date(byAdding: .day, value: refundDay - 1, to: refundMonth)!.addingTimeInterval(12 * 3600)
            guard refundDate >= buy, refundDate < rc.endOfDay(for: now) else { continue }

            let line = ["Food", "Fun", "Gifts", "Rent", "Car fund"][Int.random(in: 0..<5, using: &r)]
            let amount = roll(40...700)
            let back = Int.random(in: 0..<100, using: &r) < 70 ? amount : (amount * Double(roll(25...80)) / 100 * 100).rounded() / 100

            var rv = r
            let v = tidy(&rv, months: months, now: now, extra: [(amount, buy), (-back, refundDate)].map { var entry = rS($0.0, line, $0.1); entry.title = "The shop"; return entry })
            guard v.cashAlwaysPositive else { continue }
            checked += 1
            let f = PlanFacts(plan: v.plan, entries: v.entries, now: now)

            let givesBack = backRefund == 0 && backBuy > 0 ? back : 0
            let gap = f.totalCash - v.oracle(refundsOfEarlierMonths: givesBack)
            let where_ = "\(line) bought \(String(format: "%.0f", amount)) \(rc.dayKey(for: buy)), \(String(format: "%.0f", back)) back \(rc.dayKey(for: refundDate)), now \(rc.dayKey(for: now))"
            if gap > 0.05 { cashOver += 1 }
            else if gap < -0.05 {
                cashUnder += 1; worstCashUnder = max(worstCashUnder, -gap)
                if examples.count < 3 { examples.append("cash under by \(String(format: "%.2f", -gap)) | \(where_)") }
            }

            // The everyday budget is this month's: what the plan allows, less what this month really spent on
            // those lines. A refund of an earlier month's purchase is not this month's negative spending.
            let flexNames: Set<String> = Set(v.plan.filter { $0.isFlexible }.map { $0.name })
            let limit = v.plan.filter { $0.isFlexible }.reduce(0.0) { $0 + $1.monthlyLimit }
            let realSpend = v.entries.filter { row in
                row.isPersonalExpense && flexNames.contains(row.category) && rc.isSameMonth(row.date, now)
                    && row.date < rc.endOfDay(for: now) && !(row.amount < 0 && !rc.isSameMonth(buy, now))
            }.total
            let rightLeft = max(0, limit - max(0, realSpend))
            if f.safe.flexibleLeft > rightLeft + 0.05 {
                budgetHigh += 1; worstBudget = max(worstBudget, f.safe.flexibleLeft - rightLeft)
            }
        }
        // Cash is never overstated — the owner's rule holds.
        #expect(checked > 2000 && cashOver == 0)
        #expect(cashUnder == 0, "worst \(worstCashUnder): \(examples)")
        #expect(budgetHigh == 0, "worst \(worstBudget)")
    }
}
