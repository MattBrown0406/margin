import Foundation
import Testing
@testable import MarginLogic

// Round 13: Safe to Spend against the money that is really in the spending account today.
//
// A person's checking account is followed day by day. Funds and the tax reserve are separate pots, so
// everyday money can only come from checking. The invariant: what Today offers as "here"
// (`SafeToSpend.flexibleHere`) is never more than the cash in checking, and never more than what's left
// after the rest of this month's plan.

private struct Rng: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

@Suite struct SafeToSpendCashTests {

    @Test func todayNeverOffersMoneyThatIsntThere() {
        var over: [String] = [], overRest: [String] = []
        var worstCash = 0.0, worstRest = 0.0, considered = 0
        for round in 0..<5000 {
            var r = Rng(s: 0x5AFE13 &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1)
            func roll(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &r)) }
            func chance(_ p: Int) -> Bool { Int.random(in: 0..<100, using: &r) < p }

            let rent = roll(600...1800), phone = roll(0...150), food = roll(200...900), fun = roll(0...300)
            let carPlan = chance(60) ? roll(0...300) : 0
            let rentDay = Int(roll(1...28)), phoneDay = Int(roll(1...28))
            var plan = [PlanLine(name: "Rent", monthlyLimit: rent, isFlexible: false, dueDay: rentDay),
                        PlanLine(name: "Food", monthlyLimit: food, isFlexible: true),
                        PlanLine(name: "Fun", monthlyLimit: fun, isFlexible: true)]
            if phone > 0 { plan.append(PlanLine(name: "Phone", monthlyLimit: phone, isFlexible: false, dueDay: phoneDay)) }
            if carPlan > 0 { plan.append(PlanLine(name: "Car fund", monthlyLimit: carPlan, isFlexible: false, isFund: true)) }
            let planned = plan.reduce(0) { $0 + $1.monthlyLimit }
            let flexible = food + fun
            let months = Int(roll(1...8))
            let endMonth = chance(25) ? rD(2027, 1, 1, 0) : rD(2026, 12, 1, 0)
            let now = rc.date(byAdding: .day, value: Int(roll(0...27)), to: endMonth)!.addingTimeInterval(12 * 3600)

            var checking = 0.0, fund = 0.0, e: [LedgerEntry] = [], assigned: [NetAssigned] = [], ok = true
            func pay(_ amount: Double, _ category: String, _ date: Date) {
                let fromFund = category == "Car fund" ? min(fund, amount) : 0
                if amount - fromFund > checking + 0.005 { ok = false; return }      // would have been paid some other way
                fund -= fromFund; checking -= amount - fromFund
                e.append(rS(amount, category, date))
            }
            for back in stride(from: months, through: 0, by: -1) {
                guard ok else { break }
                let start = rc.date(byAdding: .month, value: -back, to: endMonth)!
                let key = rc.monthKey(for: start)
                let days = rc.range(of: .day, in: .month, for: start)!.count
                let lastDay = back == 0 ? min(days, rc.component(.day, from: now)) : days
                for day in 1...lastDay {
                    guard ok else { break }
                    let date = rc.date(byAdding: .day, value: day - 1, to: start)!.addingTimeInterval(12 * 3600)
                    if date >= rc.endOfDay(for: now) { continue }
                    if chance(12) { let p = roll(200...3500); checking += p; e.append(rN(p, date)) }
                    if day == min(rentDay, days), chance(90) { pay(rent, "Rent", date) }
                    if phone > 0, day == min(phoneDay, days), chance(90) { pay(phone, "Phone", date) }
                    if chance(22), flexible > 0 { pay(roll(5...Int(max(10, flexible * 0.8))), chance(60) ? "Food" : "Fun", date) }
                    if carPlan > 0, day == 10, chance(70) {
                        let amount = min(checking, carPlan)
                        checking -= amount; fund += amount
                        assigned.append(NetAssigned(month: key, target: "Car fund", kind: "fund", amount: amount, date: date))
                    }
                    if carPlan > 0, chance(3) { pay(roll(10...800), "Car fund", date) }
                    if chance(6) { let a = min(checking, roll(50...600)); if a > 0 { assigned.append(NetAssigned(month: key, target: NetAllocator.flexibleName, kind: "flexible", amount: a, date: date)) } }
                }
            }
            guard ok else { continue }
            considered += 1
            let f = PlanFacts(plan: plan, entries: e, assigned: assigned, balances: carPlan > 0 ? ["Car fund": fund] : [:], now: now)
            let here = f.safe.flexibleHere
            if here > checking + 0.05 {
                worstCash = max(worstCash, here - checking)
                if over.count < 5 { over.append("round \(round): here \(here) but checking \(checking) | now \(rc.dayKey(for: now)) plan \(planned) flex \(flexible) carry \(f.carry.money)/\(f.carry.unspent) held \(f.carry.held)") }
            }
            // What the rest of this month's plan still needs, from what is recorded as paid so far.
            let spentByLine = e.personalSpendingThisMonth(through: now, calendar: rc)
            let restOfPlan = plan.filter { !$0.isFlexible }.reduce(0) { $0 + max(0, $1.monthlyLimit - max(0, spentByLine[$1.name] ?? 0)) }
            let fundHelp = plan.contains { $0.isFund } ? fund : 0
            if here > checking + fundHelp - restOfPlan + 0.05 {
                worstRest = max(worstRest, here - (checking + fundHelp - restOfPlan))
                if overRest.count < 5 { overRest.append("round \(round): here \(here), checking \(checking), fund \(fundHelp), rest of plan \(restOfPlan) | now \(rc.dayKey(for: now))") }
            }
        }
        #expect(over.isEmpty)
    }

    /// The same, for people whose bills are metered: a utility line that some months costs more than it was planned at.
    /// Everything is recorded, the account never goes below zero, and nothing is overspent on an everyday line.
    @Test func howOftenAMeteredBillLeaksIntoSafeToSpend() {
        var over: [String] = []
        var worst = 0.0, hits = 0, considered = 0
        var carryBad = 0, carryHigh = 0.0, carryLow = 0.0
        for round in 0..<4000 {
            var r = Rng(s: 0xB111 &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1)
            func roll(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &r)) }
            func chance(_ p: Int) -> Bool { Int.random(in: 0..<100, using: &r) < p }

            let rent = roll(700...1600), power = roll(80...200), food = roll(250...700)
            let rentDay = Int(roll(1...6)), powerDay = Int(roll(8...20))
            let plan = [PlanLine(name: "Rent", monthlyLimit: rent, isFlexible: false, dueDay: rentDay),
                        PlanLine(name: "Utilities", monthlyLimit: power, isFlexible: false, dueDay: powerDay),
                        PlanLine(name: "Groceries", monthlyLimit: food, isFlexible: true)]
            let planned = plan.reduce(0) { $0 + $1.monthlyLimit }
            let months = Int(roll(2...6))
            let endMonth = rD(2026, 12, 1, 0)
            let now = rc.date(byAdding: .day, value: Int(roll(max(powerDay - 1, 1)...27)), to: endMonth)!.addingTimeInterval(12 * 3600)

            var checking = 0.0, e: [LedgerEntry] = [], ok = true
            func pay(_ amount: Double, _ category: String, _ date: Date) {
                if amount > checking + 0.005 { ok = false; return }
                checking -= amount; e.append(rS(amount, category, date))
            }
            for back in stride(from: months, through: 0, by: -1) {
                guard ok else { break }
                let start = rc.date(byAdding: .month, value: -back, to: endMonth)!
                let days = rc.range(of: .day, in: .month, for: start)!.count
                let lastDay = back == 0 ? min(days, rc.component(.day, from: now)) : days
                // Pay: a little more than the plan, early in the month.
                let payDay = Int(roll(1...3))
                // A cold month: the power bill runs over its line.
                let bill = chance(35) ? power * (1 + roll(20...180) / 100) : power
                for day in 1...lastDay {
                    guard ok else { break }
                    let date = rc.date(byAdding: .day, value: day - 1, to: start)!.addingTimeInterval(12 * 3600)
                    if date >= rc.endOfDay(for: now) { continue }
                    if day == payDay { let p = planned + roll(0...200); checking += p; e.append(rN(p, date)) }
                    if day == min(rentDay, days) { pay(rent, "Rent", date) }
                    if day == min(powerDay, days) { pay(bill, "Utilities", date) }
                    // Groceries: inside the line, spread over the month, and in the current month only up to today.
                    if day % 7 == 3, food > 0 { pay(min(food / 4, max(0, checking)), "Groceries", date) }
                }
            }
            guard ok else { continue }
            considered += 1
            let f = PlanFacts(plan: plan, entries: e, now: now)
            // Carried money against the cash that was really there on the 1st.
            let start = rc.startOfMonth(for: now)
            let onFirst = e.filter { $0.date < start }.reduce(0.0) { $0 + ($1.isIncome ? $1.amount : -$1.amount) }
            let carryGap = f.totalCash - onFirst
            if abs(carryGap) > 0.05 {
                carryBad += 1
                if carryGap > 0 { carryHigh = max(carryHigh, carryGap) } else { carryLow = max(carryLow, -carryGap) }
            }
            if f.safe.flexibleHere > checking + 0.05 {
                hits += 1; worst = max(worst, f.safe.flexibleHere - checking)
                if over.count < 5 { over.append("round \(round): here \(f.safe.flexibleHere) but checking \(checking); spokenFor.now \(f.spokenFor.now) over \(f.carry.over) | now \(rc.dayKey(for: now)) plan \(planned)") }
            }
        }
        #expect(hits == 0)
    }
}
