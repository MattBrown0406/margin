import Foundation
import Testing
@testable import MarginLogic

func aCash(_ entries: [LedgerEntry], through day: Date) -> Double {
    var c = 0.0
    for row in entries where row.date < rc.endOfDay(for: day) { c += row.isIncome ? row.amount : -row.amount }
    return (c * 100).rounded() / 100
}
/// Cash at the first moment of `now`'s month, plus refunds of earlier purchases recorded in it so far.
func aStartCash(_ entries: [LedgerEntry], now: Date) -> Double {
    let start = rc.startOfMonth(for: now)
    var c = 0.0
    for row in entries where row.date < start { c += row.isIncome ? row.amount : -row.amount }
    for row in entries where row.date >= start && row.date < rc.endOfDay(for: now) && !row.isIncome && row.amount < 0 { c -= row.amount }
    return (c * 100).rounded() / 100
}
func aLowest(_ entries: [LedgerEntry]) -> Double {
    var c = 0.0, low = 0.0
    for row in entries.sorted(by: { ($0.date, $0.isIncome ? 0 : 1) < ($1.date, $1.isIncome ? 0 : 1) }) {
        c += row.isIncome ? row.amount : -row.amount; low = min(low, c)
    }
    return (low * 100).rounded() / 100
}

// Months lived to the day, this one included: pay, bills, everyday and fund purchases, prepayments, refunds and Assign Net.
//
// The account is never allowed below zero, so nothing was "paid some other way" and two things must hold:
//   1. Safe to Spend never offers more than the money in the account.
//   2. carry's total (money + unspent + held) never claims more than the account held on the 1st.

private struct SRng: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

private struct Sim {
    var rng: SRng
    var cash = 0.0
    var entries: [LedgerEntry] = []
    var assigned: [NetAssigned] = []
    mutating func roll(_ r: ClosedRange<Int>) -> Double { Double(Int.random(in: r, using: &rng)) }
    mutating func chance(_ p: Int) -> Bool { Int.random(in: 0..<100, using: &rng) < p }
    mutating func pay(_ amount: Double, _ date: Date) { cash += amount; entries.append(rN(amount, date)) }
    /// Spends at most what's in the account, so the history is always payable.
    mutating func spend(_ amount: Double, _ category: String, _ date: Date) -> Double {
        let real = min(amount, (cash * 100).rounded() / 100)
        guard real > 0.005 else { return 0 }
        cash -= real; entries.append(rS(real, category, date)); return real
    }
}

private struct Shape {
    var funds = true
    var tax = true
    var assigns = true
    var prepay = true
    var overspend = true
    var refunds = true
    var skipPay = true
    /// false: Assign Net never puts anything in a fund or the tax reserve.
    var assignPots = true
    /// More fund and tax purchases this month.
    var busyCurrentMonth = false
    /// false: Assign Net never names everyday spending.
    var assignFlexible = true
}

@Suite struct LivedMonthTests {

    private func run(rounds: Int, seed: UInt64, shape: Shape, label: String) -> (safe: Int, carry: Int, worstSafe: Double, worstCarry: Double, shown: [String]) {
        var safeBad = 0, carryBad = 0, worstSafe = 0.0, worstCarry = 0.0, shown: [String] = []
        for round in 0..<rounds {
            var s = Sim(rng: SRng(s: seed &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1))
            let rent = s.roll(600...2200), power = s.roll(60...300), food = s.roll(300...1200), fun = s.roll(50...400)
            let carPlan = shape.funds ? s.roll(0...400) : 0, taxPlan = shape.tax ? s.roll(0...600) : 0
            let rentDue = Int(s.roll(1...28)), powerDue = Int(s.roll(5...27))
            var plan = [PlanLine(name: "Rent", monthlyLimit: rent, isFlexible: false, dueDay: rentDue),
                        PlanLine(name: "Power", monthlyLimit: power, isFlexible: false, dueDay: powerDue),
                        PlanLine(name: "Food", monthlyLimit: food, isFlexible: true),
                        PlanLine(name: "Fun", monthlyLimit: fun, isFlexible: true)]
            if shape.funds { plan.append(PlanLine(name: "Car fund", monthlyLimit: carPlan, isFlexible: false, isFund: true)) }
            if shape.tax { plan.append(PlanLine(name: "Tax reserve", monthlyLimit: taxPlan, isFlexible: false)) }
            let planned = plan.reduce(0) { $0 + $1.monthlyLimit }
            let months = Int(s.roll(1...4))
            let today = Int(s.roll(1...28))
            let now = rD(2026, 12, today)
            let start = rc.startOfMonth(for: now)

            // A float, so early bills are payable.
            s.pay(s.roll(0...3) * 500, rc.date(byAdding: .day, value: -1, to: rc.date(byAdding: .month, value: -months, to: start)!)!.addingTimeInterval(12 * 3600))

            func live(_ monthStart: Date, isCurrent: Bool) {
                let days = rc.range(of: .day, in: .month, for: monthStart)!.count
                func day(_ n: Int) -> Date { rc.date(byAdding: .day, value: min(max(1, n), days) - 1, to: monthStart)!.addingTimeInterval(12 * 3600) }
                let key = rc.monthKey(for: monthStart)
                let limit = isCurrent ? today : days
                // Pay: nothing at all sometimes, else one or two transfers.
                var received = 0.0
                if !(shape.skipPay && s.chance(15)) {
                    let count = s.chance(30) ? 2 : 1
                    for i in 0..<count {
                        let when = Int(s.roll(1...days))
                        guard when <= limit else { continue }
                        let amount = (planned / Double(count)) * (s.roll(60...160) / 100)
                        s.pay((amount * 100).rounded() / 100, day(when)); received += amount
                    }
                }
                // Bills, sometimes a little over, sometimes paid ahead for next month too.
                var spentOn: [String: Double] = [:]
                for bill in plan where bill.dueDay != nil && !bill.isFlexible && !bill.isFund {
                    guard let due = bill.dueDay else { continue }
                    let over = shape.overspend && s.chance(20) ? s.roll(10...300) : 0
                    let when = min(due, days)
                    if when <= limit { spentOn[bill.name, default: 0] += s.spend(bill.monthlyLimit + over, bill.name, day(when)) }
                    if shape.prepay && s.chance(15), days - 3 <= limit {
                        _ = s.spend(bill.monthlyLimit, bill.name, day(max(1, min(days, days - Int(s.roll(0...5))))))
                    }
                }
                // Everyday spending across the month, sometimes past the pot.
                let everyday = plan.filter(\.isFlexible).reduce(0) { $0 + $1.monthlyLimit }
                let share = shape.overspend ? s.roll(40...150) / 100 : s.roll(40...100) / 100
                let target = everyday * share * (isCurrent ? Double(today) / Double(days) : 1)
                let slices = Int(s.roll(1...4))
                for _ in 0..<slices {
                    let when = Int(s.roll(1...limit))
                    _ = s.spend((target / Double(slices) * 100).rounded() / 100, s.chance(50) ? "Food" : "Fun", day(when))
                }
                // A fund purchase now and then.
                if shape.funds, carPlan > 0, s.chance(shape.busyCurrentMonth && isCurrent ? 70 : 20) {
                    let when = Int(s.roll(1...limit))
                    _ = s.spend(s.roll(50...2000), "Car fund", day(when))
                }
                if shape.tax, taxPlan > 0, s.chance(shape.busyCurrentMonth && isCurrent ? 40 : 10) {
                    let when = Int(s.roll(1...limit))
                    _ = s.spend(s.roll(50...2500), "Tax reserve", day(when))
                }
                // A refund of something earlier.
                if shape.refunds, s.chance(18), let victim = s.entries.filter({ !$0.isIncome && $0.amount > 0 && $0.date < day(limit) }).last {
                    let when = Int(s.roll(1...limit))
                    let back = min(victim.amount, s.roll(10...400))
                    s.cash += back
                    s.entries.append(rS(-back, victim.category, day(when)))
                }
                // Assign Net, as the screen suggests it, for what came in.
                if shape.assigns, received > 0.005, s.chance(70) {
                    let targets = NetAllocator.targets(lines: plan, taxLineName: "Tax reserve", assigned: [:], spent: spentOn)
                    let share = s.chance(70) ? 1.0 : s.roll(30...90) / 100
                    for line in NetAllocator.suggest(amount: received * share, targets: targets, now: day(min(limit, days)), nextIncome: nil, surplusTarget: shape.funds && shape.assignPots && s.chance(40) ? "Car fund" : nil, calendar: rc) {
                        if !shape.assignPots && [AllocationTarget.Kind.fund, .tax, .extra].contains(line.kind) { continue }
                        if !shape.assignFlexible && line.kind == .flexible { continue }
                        s.assigned.append(NetAssigned(month: key, target: line.name, kind: line.kind.rawValue, amount: (line.amount * 100).rounded() / 100, date: day(min(limit, days))))
                    }
                }
            }

            for back in stride(from: months, through: 1, by: -1) { live(rc.date(byAdding: .month, value: -back, to: start)!, isCurrent: false) }
            live(start, isCurrent: true)

            // The account never went below zero by construction; confirm, then measure.
            let e = s.entries
            guard aLowest(e) >= -0.005 else { continue }
            let f = PlanFacts(plan: plan, entries: e, assigned: s.assigned, now: now)
            let cashNow = aCash(e, through: now), startNow = aStartCash(e, now: now)
            if f.safe.flexibleHere > cashNow + 0.05 {
                safeBad += 1; worstSafe = max(worstSafe, f.safe.flexibleHere - cashNow)
                if shown.count < 6 {
                    var out = "SAFE round \(round): flexibleHere \(f.safe.flexibleHere) vs cash \(cashNow)\n    NOW \(rc.dayKey(for: now))\n"
                    for p in plan { out += "    PLAN \(p.name)=\(p.monthlyLimit) flex=\(p.isFlexible) fund=\(p.isFund) due=\(p.dueDay ?? 0)\n" }
                    for row in e.sorted(by: { $0.date < $1.date }) { out += "    \(rc.dayKey(for: row.date))  \(row.isIncome ? "NET" : row.category)  \(row.amount)\n" }
                    for a in s.assigned { out += "    ASSIGN \(a.month) \(a.kind) \(a.target) \(a.amount)\n" }
                    out += "    carry money=\(f.carry.money) unspent=\(f.carry.unspent) held=\(f.carry.held) paidAhead=\(f.carry.paidAhead) over=\(f.carry.over)\n"
                    out += "    funding=\(String(describing: f.funding)) spokenFor=\(f.spokenFor)"
                    shown.append(out)
                }
            }
            if f.totalCash > startNow + 0.05 {
                carryBad += 1; worstCarry = max(worstCarry, f.totalCash - startNow)
                if shown.count < 8 {
                    var out = "CARRY round \(round): total \(f.totalCash) vs start cash \(startNow)\n    NOW \(rc.dayKey(for: now))\n"
                    for p in plan { out += "    PLAN \(p.name)=\(p.monthlyLimit) flex=\(p.isFlexible) fund=\(p.isFund) due=\(p.dueDay ?? 0)\n" }
                    for row in e.sorted(by: { $0.date < $1.date }) { out += "    \(rc.dayKey(for: row.date))  \(row.isIncome ? "NET" : row.category)  \(row.amount)\n" }
                    for a in s.assigned { out += "    ASSIGN \(a.month) \(a.kind) \(a.target) \(a.amount)\n" }
                    out += "    carry money=\(f.carry.money) unspent=\(f.carry.unspent) held=\(f.carry.held) paidAhead=\(f.carry.paidAhead)"
                    shown.append(out)
                }
            }
        }
        return (safeBad, carryBad, worstSafe, worstCarry, shown)
    }

    @Test func plainMonth() {
        let r = run(rounds: 4000, seed: 0xA11CE, shape: Shape(funds: false, tax: false, assigns: false, prepay: false, overspend: false, refunds: false, skipPay: false), label: "plain")
        #expect(r.safe == 0 && r.carry == 0, "\(r.shown.first ?? "")")
    }
    @Test func overspendingOnly() {
        let r = run(rounds: 4000, seed: 0xB0B, shape: Shape(funds: false, tax: false, assigns: false, prepay: false, refunds: false), label: "overspend")
        #expect(r.safe == 0 && r.carry == 0, "\(r.shown.first ?? "")")
    }
    @Test func assignmentsOnly() {
        let r = run(rounds: 4000, seed: 0xC0FFEE, shape: Shape(funds: false, tax: false, prepay: false, overspend: false, refunds: false), label: "assign")
        #expect(r.safe == 0 && r.carry == 0, "\(r.shown.first ?? "")")
    }
    @Test func fundsAndTax() {
        let r = run(rounds: 4000, seed: 0xD00D, shape: Shape(assigns: false, prepay: false, overspend: false, refunds: false), label: "funds+tax")
        #expect(r.safe == 0 && r.carry == 0, "\(r.shown.first ?? "")")
    }
    @Test func prepaidBills() {
        let r = run(rounds: 4000, seed: 0xE11E, shape: Shape(funds: false, tax: false, assigns: false, overspend: false, refunds: false), label: "prepay")
        #expect(r.safe == 0 && r.carry == 0, "\(r.shown.first ?? "")")
    }
    @Test func everything() {
        let r = run(rounds: 6000, seed: 0xF00D, shape: Shape(), label: "everything")
        #expect(r.safe == 0 && r.carry == 0, "\(r.shown.first ?? "")")
    }
    /// Everything except putting Assign Net money in a pot, plus a much busier current month.
    @Test func everythingButPotAssignments() {
        let r = run(rounds: 8000, seed: 0x1234, shape: Shape(assignPots: false, busyCurrentMonth: true), label: "no-pot-assign, busy")
        #expect(r.safe == 0 && r.carry == 0, "\(r.shown.first ?? "")")
    }
    /// The same with a much busier current month.
    @Test func everythingInABusyMonth() {
        let r = run(rounds: 6000, seed: 0x9999, shape: Shape(busyCurrentMonth: true), label: "everything, busy")
        #expect(r.safe == 0 && r.carry == 0, "\(r.shown.first ?? "")")
    }

    @Test func isolate() {
        var worst: [(String, Int, Double)] = []
        let shapes: [(String, Shape)] = [
            ("refunds only", Shape(funds: false, tax: false, assigns: false, prepay: false, overspend: false)),
            ("overspend+refunds", Shape(funds: false, tax: false, assigns: false, prepay: false)),
            ("funds+refunds", Shape(tax: false, assigns: false, prepay: false, overspend: false)),
            ("tax+refunds", Shape(funds: false, assigns: false, prepay: false, overspend: false)),
            ("assign+refunds", Shape(funds: false, tax: false, prepay: false, overspend: false)),
            ("prepay+refunds", Shape(funds: false, tax: false, assigns: false, overspend: false)),
            ("funds+assign", Shape(tax: false, prepay: false, overspend: false, refunds: false)),
            ("funds+overspend", Shape(tax: false, assigns: false, prepay: false, refunds: false)),
            ("assign+overspend", Shape(funds: false, tax: false, prepay: false, refunds: false)),
            ("assign+prepay", Shape(funds: false, tax: false, overspend: false, refunds: false)),
            ("tax+assign", Shape(funds: false, prepay: false, overspend: false, refunds: false)),
            ("funds+assign+overspend", Shape(tax: false, prepay: false, refunds: false)),
        ]
        for (name, shape) in shapes {
            let r = run(rounds: 3000, seed: 0x5EED, shape: shape, label: name)
            worst.append((name, r.carry, r.worstCarry))
        }
    }
}
