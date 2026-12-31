import Foundation
import Testing
@testable import MarginLogic

// A second, independently written simulator of a person's real cash, against carried money and fund balances.
//
// Scope, matching what `NetCarry.carry` promises: `carry` describes the position at the START of the current
// month (current-month purchases are handled by `Affordability.spokenFor`, not by `carry`). So the current month
// only ever sees pay arriving, refunds, tax payments and balance edits — never new purchases or new savings.
private let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
private func d(_ y: Int, _ m: Int, _ day: Int, _ h: Int = 12) -> Date { utc.date(from: DateComponents(year: y, month: m, day: day, hour: h))! }
private func net(_ amount: Double, _ date: Date) -> LedgerEntry { LedgerEntry(date: date, amount: amount, category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net") }
private func spend(_ amount: Double, _ category: String, _ date: Date) -> LedgerEntry { LedgerEntry(date: date, amount: amount, category: category, isIncome: false, ledgerScope: "personal") }

private struct Rng: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

private struct Person {
    var rng: Rng
    var checking = 0.0
    var fundCash: [String: Double] = [:]
    var reserve = 0.0
    /// What the app stores as each fund's balance ("In it now" in the line editor).
    var shown: [String: Double] = [:]
    /// When each balance was last typed (`fundBalanceDate`).
    var typedAt: [String: Date] = [:]
    var paid: [String: [String: Double]] = [:]
    var reserveAdjustment = 0.0
    var entries: [LedgerEntry] = []
    var assigned: [NetAssigned] = []
    var moved: [NetAssigned] = []
    var setAside: [String: Double] = [:]
    var taxPaid: [(date: Date, amount: Double, fromReserve: Double)] = []
    var open: [(amount: Double, category: String, fromFund: Double, fromReserve: Double, date: Date)] = []

    mutating func roll(_ r: ClosedRange<Int>) -> Double { Double(Int.random(in: r, using: &rng)) }
    mutating func chance(_ p: Int) -> Bool { Int.random(in: 0..<100, using: &rng) < p }
    mutating func pick<T>(_ xs: [T]) -> T { xs[Int.random(in: 0..<xs.count, using: &rng)] }
    var realCash: Double { checking + fundCash.values.reduce(0, +) + reserve }
}

private let funds = ["Car fund", "Vacation"]
private let taxName = "Tax reserve"

/// What the run is allowed to do, so one mechanism can be isolated from another.
struct Levers {
    /// A windfall put in a fund by raising its balance, beyond the plan's monthly amount.
    var handWindfall = false
    /// The balance corrected by hand to what the fund really holds.
    var correctsByHand = false
    /// Purchases get refunded (full, partial, larger, or booked to another line).
    var refunds = true
    /// The plan's amounts are what they always were (false: raised or lowered today, applied backwards).
    var stablePlan = true
    /// The plan's monthly amount put in a fund by typing its balance is recorded, as the editor does when told it came from Net.
    var recordsHandMoves = false
    /// Balances are typed to what the fund really holds, and the app knows when.
    var knowsWhenTyped = false
    var rollovers = true
    var taxReserve = true
    var fundLines = true
    var bigSpending = true
    var prepaidBills = true
    var flexAssign = true
    var extraAssign = true
    var manyMonths = true
    var startingBalances = true
    var years = false
    /// The plan is edited in some months, and the app keeps what it was before (`PlanLine.past`).
    var editsAlongTheWay = false
}

@Suite struct CashSimulatorTests {

    /// Histories longer than a year: what came in long ago still counts, and never for more than is there.
    @Test func yearsOfMoneyNeverCountMoreThanIsThere() {
        let f = run(rounds: 500, seed: 0x7EA5, levers: Levers(refunds: false, years: true), label: "years")
        #expect(f.isEmpty, "\(f.prefix(3))")
    }

    private func run(rounds: Int, seed: UInt64, levers: Levers, label: String) -> [String] {
        var failures: [String] = []
        var worst = 0.0, total = 0
        for round in 0..<rounds {
            var p = Person(rng: Rng(s: seed &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1))
            let mortgage = p.roll(1500...3500), food = p.roll(600...2000), fun = p.roll(100...600)
            var carPlan = p.roll(0...800), vacPlan = p.roll(0...600), taxPlan = p.roll(0...900)
            let dueDay = Int(p.roll(1...31))
            // What the plan said while the months below were lived.
            var livedCar = carPlan, livedVac = vacPlan; let livedTax = taxPlan
            if !levers.stablePlan {
                carPlan = p.roll(0...2500); vacPlan = p.roll(0...1500); taxPlan = p.roll(0...2000)
            }
            var lines = [PlanLine(name: "Mortgage", monthlyLimit: mortgage, isFlexible: false, dueDay: dueDay),
                         PlanLine(name: "Food", monthlyLimit: food, isFlexible: true),
                         PlanLine(name: "Fun", monthlyLimit: fun, isFlexible: true),
                         PlanLine(name: "Car fund", monthlyLimit: carPlan, isFlexible: false, isFund: true),
                         PlanLine(name: "Vacation", monthlyLimit: vacPlan, isFlexible: false, isFund: true),
                         PlanLine(name: taxName, monthlyLimit: taxPlan, isFlexible: false)]
            _ = livedTax
            if !levers.fundLines { carPlan = 0; vacPlan = 0 }
            if !levers.taxReserve { taxPlan = 0 }
            for f in funds { let b = levers.startingBalances && p.chance(45) ? p.roll(0...4000) : 0; p.fundCash[f] = b; p.shown[f] = b }
            p.reserveAdjustment = levers.startingBalances && levers.taxReserve && p.chance(25) ? p.roll(0...2500) : 0
            p.reserve = p.reserveAdjustment

            var habit: [String: Int] = [:], lowers: [String: Bool] = [:], stale: [String: Bool] = [:]
            for f in funds { habit[f] = Int(p.roll(0...2)); lowers[f] = p.chance(60); stale[f] = p.chance(20) && !levers.knowsWhenTyped }

            let months = levers.years ? Int(p.roll(13...40)) : levers.manyMonths ? Int(p.roll(1...15)) : Int(p.roll(1...3))
            let endMonth = p.chance(30) ? d(2027, 1, 1, 0) : d(2026, 12, 1, 0)
            let now = utc.date(byAdding: .day, value: Int(p.roll(0...20)), to: endMonth)!.addingTimeInterval(12 * 3600)

            /// `BudgetEditor.balanceTyped`.
            func type(_ fund: String, _ date: Date) {
                guard levers.knowsWhenTyped, funds.contains(fund), let old = p.shown[fund], let now = p.fundCash[fund], abs(old - now) > 0.004 else { return }
                p.shown[fund] = now
                guard let typed = FundBalance.typed(now, was: old, entries: p.entries.filter { $0.isPersonalExpense && $0.category == fund }, paid: p.paid[fund] ?? [:], asOf: p.typedAt[fund], now: date, calendar: utc) else { return }
                p.paid[fund] = typed.paid; p.typedAt[fund] = typed.asOf
            }
            func buy(_ amount: Double, _ category: String, _ date: Date) {
                var fromFund = 0.0, fromReserve = 0.0
                if funds.contains(category) { fromFund = min(p.fundCash[category] ?? 0, amount) }
                if category == taxName { fromReserve = min(p.reserve, amount) }
                guard amount - fromFund - fromReserve <= p.checking + 0.001 else { return }
                p.fundCash[category] = (p.fundCash[category] ?? 0) - fromFund
                p.reserve -= fromReserve
                p.checking -= amount - fromFund - fromReserve
                if !levers.knowsWhenTyped, lowers[category] == true { p.shown[category] = max(0, (p.shown[category] ?? 0) - fromFund) }
                p.entries.append(spend(amount, category, date))
                if lowers[category] == true { type(category, date) }
                p.open.append((amount, category, fromFund, fromReserve, date))
            }

            for back in stride(from: months, through: 0, by: -1) {
                let start = utc.date(byAdding: .month, value: -back, to: endMonth)!
                let key = utc.monthKey(for: start)
                let days = utc.range(of: .day, in: .month, for: start)!.count
                let current = back == 0
                let lastDay = current ? min(days, utc.component(.day, from: now)) : days
                let savingsDay = Int(p.roll(8...12))
                if levers.editsAlongTheWay, back < months, p.chance(35) {
                    let i = Int(p.roll(0...5)), last = utc.monthKey(for: start.addingTimeInterval(-86_400))
                    lines[i].past.append(PastPlan(through: last, line: lines[i])); lines[i].monthlyLimit = p.roll(0...3000)
                    livedCar = lines[3].monthlyLimit; livedVac = lines[4].monthlyLimit
                }
                for day in 1...lastDay {
                    let date = utc.date(byAdding: .day, value: day - 1, to: start)!.addingTimeInterval(12 * 3600)
                    if date >= utc.endOfDay(for: now) { continue }
                    if p.chance(8) || (back == months && day == 1) { let pay = p.roll(400...12_000); p.checking += pay; p.entries.append(net(pay, date)) }
                    if !current {
                        if day == min(dueDay, days) && p.chance(80) { buy(mortgage, "Mortgage", date) }
                        if levers.prepaidBills, day == days && p.chance(20) { buy(mortgage, "Mortgage", date) }      // next month's, paid ahead
                        let cap = levers.bigSpending ? [400, 2500, 9000][round % 3] : 300
                        var where_ = ["Food", "Fun", "Gone"]
                        if levers.fundLines { where_ += ["Car fund", "Vacation"] }
                        if levers.taxReserve { where_ += [taxName] }
                        if p.chance(25) { buy(p.roll(5...cap), p.pick(where_), date) }
                    }
                    if levers.taxReserve, p.chance(4) { let t = p.roll(100...2000); p.reserve += t; p.setAside[key, default: 0] += t }
                    if day == savingsDay, !current {
                        for f in funds {
                            let planAmount = f == "Car fund" ? livedCar : livedVac
                            guard habit[f]! < 2, planAmount > 0 else { continue }
                            let amount = min(p.checking, planAmount)
                            if amount > 0 {
                                p.checking -= amount; p.fundCash[f]! += amount
                                if stale[f] != true { p.shown[f]! += amount }
                                if habit[f] == 0 || (levers.recordsHandMoves && stale[f] != true) { p.assigned.append(NetAssigned(month: key, target: f, kind: "fund", amount: amount, date: date)) }
                            }
                        }
                        if levers.extraAssign, p.chance(12) { let e = min(p.checking, p.roll(0...1500)); p.checking -= e; p.assigned.append(NetAssigned(month: key, target: "Peace", kind: "extra", amount: e, date: date)) }
                        if levers.taxReserve, p.chance(20), livedTax > 0 { let t = min(p.checking, p.roll(0...800)); p.checking -= t; p.reserve += t; p.assigned.append(NetAssigned(month: key, target: taxName, kind: "tax", amount: t, date: date)) }
                        if levers.flexAssign, p.chance(12) { p.assigned.append(NetAssigned(month: key, target: NetAllocator.flexibleName, kind: "flexible", amount: p.roll(100...2500), date: date)) }
                        if levers.handWindfall, p.chance(10) {
                            let f = p.pick(funds), more = min(p.checking, p.roll(500...6000))
                            p.checking -= more; p.fundCash[f]! += more; p.shown[f]! += more
                            p.assigned.append(NetAssigned(month: key, target: f, kind: "extra", amount: more, date: date))
                        }
                    }
                    if levers.rollovers, day == 2, back < months, !current, p.chance(10) {
                        let f = p.pick(funds), amount = min(p.checking, p.roll(50...900))
                        p.checking -= amount; p.fundCash[f]! += amount; p.shown[f]! += amount
                        p.moved.append(NetAssigned(month: key, target: f, kind: "rollover", amount: amount, date: date))
                    }
                    if levers.taxReserve, p.chance(2) {
                        let paid = min(p.reserve, p.roll(100...3000)), amount = paid + Double(p.taxPaid.count) / 100 + 0.5
                        let both = !current && p.chance(35)
                        if !p.entries.contains(where: { $0.category == taxName && abs($0.amount - amount) < 1 && abs($0.date.timeIntervalSince(date)) < 16 * 86_400 }) {
                            p.reserve -= paid; p.taxPaid.append((date, amount, paid))
                            if both { p.entries.append(spend(paid, taxName, date)) }
                        }
                    }
                    if levers.refunds, p.chance(9), !p.open.isEmpty {
                        let i = Int(p.roll(0...(p.open.count - 1))), it = p.open.remove(at: i)
                        let share: Double = p.pick([1.0, 1.0, 0.5, 0.25, 1.2] as [Double])
                        let amount = (it.amount * share * 100).rounded() / 100
                        let fund = min(it.fromFund, amount), res = min(it.fromReserve, max(0, amount - fund))
                        let category: String = p.chance(8) ? p.pick(["Food", "Fun", "Gone"] as [String]) : it.category
                        if category == it.category {
                            p.fundCash[category] = (p.fundCash[category] ?? 0) + fund
                            if category == taxName { p.reserve += res }
                            p.checking += amount - fund - res
                            if !levers.knowsWhenTyped, lowers[category] == true { p.shown[category] = (p.shown[category] ?? 0) + fund }
                        } else {
                            p.checking += amount
                        }
                        p.entries.append(spend(-amount, category, date))
                        if lowers[category] == true { type(category, date) }
                    }
                    if levers.correctsByHand, p.chance(2) { let f = p.pick(funds); if levers.knowsWhenTyped { type(f, date) } else { p.shown[f] = p.fundCash[f] } }
                }
            }

            var balances = p.shown
            balances[taxName] = p.reserveAdjustment + p.setAside.values.reduce(0, +) + p.assigned.filter { $0.kind == "tax" }.reduce(0) { $0 + $1.amount }
            let c = NetCarry.carry(nets: p.entries.filter(\.isNet).map { ($0.date, $0.amount) }, entries: p.entries, lines: lines,
                                   assigned: p.assigned, taxLineName: taxName, setAside: p.setAside, balances: balances, balancesAt: p.typedAt, fundPaid: p.paid,
                                   moved: p.moved, taxPaid: p.taxPaid, now: now, calendar: utc)
            let counted = c.money + c.unspent + c.held.values.reduce(0, +)
            let real = p.realCash
            if counted > real + 0.05 {
                total += 1
                if counted - real > worst { worst = counted - real }
                if failures.count < 5 {
                    failures.append("[\(label)] round \(round): counted \(counted) of real \(real) (over by \(counted - real)); money \(c.money) unspent \(c.unspent) held \(c.held) | checking \(p.checking) fundCash \(p.fundCash) reserve \(p.reserve) shown \(p.shown) | months \(months) habit \(habit) lowers \(lowers) stale \(stale) now \(now)")
                }
            }
        }
        if total > 0 { failures.append("[\(label)] \(total) of \(rounds) overstated, worst \(worst)") }
        return failures
    }

    /// Nothing exotic: stable plan, no hand-typed balances, with refunds.
    @Test func plainLiving() {
        let f = run(rounds: 1500, seed: 0xA11CE, levers: Levers(), label: "plain")
        #expect(f.isEmpty, "\(f)")
    }

    /// Stable plan, no refunds at all: isolates everything else.
    @Test func noRefunds() {
        let f = run(rounds: 1500, seed: 0x5EED, levers: Levers(refunds: false), label: "no-refunds")
        #expect(f.isEmpty, "\(f)")
    }

    /// The plan's amounts edited today, applied backwards over the window.
    @Test func planEditedToday() {
        let f = run(rounds: 1500, seed: 0xC0FFEE, levers: Levers(refunds: false, stablePlan: false, recordsHandMoves: true), label: "plan-edited")
        #expect(f.isEmpty, "\(f)")
    }

    /// The plan edited every few months, each month going by the one it had.
    @Test func plansThatChangedAlongTheWay() {
        for (years, refunds) in [(false, true), (true, false)] {
            let f = run(rounds: years ? 400 : 1500, seed: 0xED17, levers: Levers(refunds: refunds, recordsHandMoves: true, years: years, editsAlongTheWay: true), label: "edited-along")
            #expect(f.isEmpty, "\(f.prefix(3))")
        }
    }

    /// Balances typed after most purchases and refunds.
    @Test func typedBalances() {
        let f = run(rounds: 1500, seed: 0x5AFE, levers: Levers(correctsByHand: true, recordsHandMoves: true, knowsWhenTyped: true), label: "typed")
        #expect(f.isEmpty, "\(f)")
    }

    /// Windfalls moved into a fund by raising its balance, recorded as the editor does.
    @Test func handWindfall() {
        let f = run(rounds: 1500, seed: 0xBEEF, levers: Levers(handWindfall: true, refunds: false), label: "hand-windfall")
        #expect(f.isEmpty, "\(f)")
    }
}
