import Foundation
import Testing
@testable import MarginLogic

// Invariants the screens must keep, over realistic random histories.

private struct Rng: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

@Suite struct MoneyInvariantTests {

    @Test func screensStayConsistent() {
        var notes: [String] = []
        for round in 0..<6000 {
            var r = Rng(s: UInt64(round) &* 0x9E3779B97F4A7C15 &+ 0xD1CE | 1)
            func roll(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &r)) }
            func chance(_ p: Int) -> Bool { Int.random(in: 0..<100, using: &r) < p }

            let rentAmount = roll(600...2200), foodAmount = roll(300...1100), funAmount = roll(0...400)
            let carAmount = roll(0...500), taxAmount = roll(0...700)
            let dueDay = Int(roll(1...31))
            let plan = [PlanLine(name: "Rent", monthlyLimit: rentAmount, isFlexible: false, dueDay: dueDay),
                        PlanLine(name: "Food", monthlyLimit: foodAmount, isFlexible: true),
                        PlanLine(name: "Fun", monthlyLimit: funAmount, isFlexible: true),
                        PlanLine(name: "Car fund", monthlyLimit: carAmount, isFlexible: false, isFund: true),
                        PlanLine(name: "Tax reserve", monthlyLimit: taxAmount, isFlexible: false)]
            let planned = plan.reduce(0) { $0 + $1.monthlyLimit }
            let flexible = foodAmount + funAmount
            let months = Int(roll(1...8))
            let endMonth = chance(30) ? rD(2027, 1, 1, 0) : rD(2026, 12, 1, 0)
            let now = rc.date(byAdding: .day, value: Int(roll(0...27)), to: endMonth)!.addingTimeInterval(12 * 3600)

            var e: [LedgerEntry] = []
            var assigned: [NetAssigned] = []
            for back in stride(from: months, through: 0, by: -1) {
                let start = rc.date(byAdding: .month, value: -back, to: endMonth)!
                let key = rc.monthKey(for: start)
                let days = rc.range(of: .day, in: .month, for: start)!.count
                let last = back == 0 ? min(days, rc.component(.day, from: now)) : days
                for _ in 0..<Int(roll(1...3)) {
                    let day = Int(roll(1...last))
                    e.append(rN(roll(200...Int(max(300, planned))), rc.date(byAdding: .day, value: day - 1, to: start)!.addingTimeInterval(12 * 3600)))
                }
                if chance(90) { e.append(rS(rentAmount, "Rent", rc.date(byAdding: .day, value: min(dueDay, days) - 1, to: start)!.addingTimeInterval(12 * 3600))) }
                for name in ["Food", "Fun"] {
                    let limit = name == "Food" ? foodAmount : funAmount
                    guard limit > 0 else { continue }
                    e.append(rS(roll(0...Int(limit * 1.4)), name, rc.date(byAdding: .day, value: Int(roll(1...last)) - 1, to: start)!.addingTimeInterval(12 * 3600)))
                }
                if chance(20), carAmount > 0 { e.append(rS(roll(10...Int(max(20, carAmount * 4))), "Car fund", rc.date(byAdding: .day, value: Int(roll(1...last)) - 1, to: start)!.addingTimeInterval(12 * 3600))) }
                if chance(10) { e.append(rS(-roll(10...400), chance(50) ? "Food" : "Fun", rc.date(byAdding: .day, value: Int(roll(1...last)) - 1, to: start)!.addingTimeInterval(12 * 3600))) }
                if chance(30), carAmount > 0 { assigned.append(NetAssigned(month: key, target: "Car fund", kind: "fund", amount: roll(10...Int(max(20, carAmount))), date: rc.date(byAdding: .day, value: 9, to: start)!)) }
                if chance(20) { assigned.append(NetAssigned(month: key, target: NetAllocator.flexibleName, kind: "flexible", amount: roll(10...Int(max(20, flexible))), date: rc.date(byAdding: .day, value: 9, to: start)!)) }
                if chance(10) { assigned.append(NetAssigned(month: key, target: "Peace", kind: "extra", amount: roll(10...600), date: rc.date(byAdding: .day, value: 9, to: start)!)) }
            }

            let f = PlanFacts(plan: plan, entries: e, assigned: assigned, now: now)
            func fail(_ what: String) { if notes.count < 12 { notes.append("round \(round): \(what) | now \(rc.dayKey(for: now)) plan \(planned) flex \(flexible)") } }

            // Safe to Spend can never offer more than the flexible budget has left, nor more than received money funds.
            if f.safe.safeToday > f.safe.flexibleLeft + 0.005 { fail("safeToday \(f.safe.safeToday) > flexibleLeft \(f.safe.flexibleLeft)") }
            if f.safe.safeToday > f.safe.fundedLeft + 0.005 { fail("safeToday \(f.safe.safeToday) > fundedLeft \(f.safe.fundedLeft)") }
            if f.safe.safeToday < -0.005 { fail("safeToday negative \(f.safe.safeToday)") }
            if let funding = f.funding, funding.limit > flexible + 0.005 { fail("funding.limit \(funding.limit) > flexible \(flexible)") }
            if let funding = f.funding, funding.limit < -0.005 { fail("funding.limit negative") }

            // Nothing carried, unspent or held may be negative.
            if f.carry.money < -0.005 || f.carry.unspent < -0.005 { fail("negative carry \(f.carry.money)/\(f.carry.unspent)") }
            for (name, amount) in f.carry.held where amount < -0.005 && name != "Tax reserve" { fail("fund \(name) holds \(amount)") }

            // Assign Net never suggests more than there is to assign.
            let spentByLine = Dictionary(e.filter { $0.isPersonalExpense && rc.isSameMonth($0.date, now) }.map { ($0.category, $0.amount) }, uniquingKeysWith: +)
            let key = rc.monthKey(for: now)
            var already = Dictionary(assigned.filter { $0.month == key && $0.kind != "extra" }.map { ($0.target, $0.amount) }, uniquingKeysWith: +)
            for (name, amount) in f.carry.paidAhead { already[name, default: 0] += amount }
            let targets = NetAllocator.targets(lines: plan, taxLineName: "Tax reserve", assigned: already, spent: spentByLine)
            let suggestion = NetAllocator.suggest(amount: f.leftToAssign, targets: targets, now: now, nextIncome: nil, surplusTarget: nil, calendar: rc)
            let total = suggestion.reduce(0) { $0 + $1.amount }
            if total > f.leftToAssign + 0.005 { fail("suggested \(total) > leftToAssign \(f.leftToAssign)") }
            if suggestion.contains(where: { $0.amount < -0.005 }) { fail("negative suggestion") }

            // A verdict of "it fits this month's flexible money" must be covered by money that is here.
            let ask = max(1, (f.safe.flexibleHere * 100).rounded() / 100)
            let verdict = f.afford(ask, rc.startOfMonth(for: now))
            if verdict.level != .notYet, ask > f.safe.flexibleHere + 0.005, verdict.headline.contains("fits in this month") {
                fail("afford said yes to \(ask) with \(f.safe.flexibleHere) here")
            }
            // Coverage must not claim a day already gone.
            if let through = f.coverage.through, through < rc.startOfDay(for: now), !rc.isSameMonth(through, now) || through < rc.startOfMonth(for: now) {
                if through < rc.startOfDay(for: now) && f.coverage.nextMonth.map({ rc.isSameMonth($0, now) }) == true { fail("coverage through \(rc.dayKey(for: through)) is in the past") }
            }
            // The forecast's current month may never count money twice.
            if let first = f.forecast.first, first.carriedIn > f.carry.money + 0.005 { fail("carriedIn \(first.carriedIn) > carry.money \(f.carry.money)") }
        }
        print("invariants: \(notes.count) notes")
        for n in notes { print("  \(n)") }
        #expect(notes.isEmpty)
    }
}
