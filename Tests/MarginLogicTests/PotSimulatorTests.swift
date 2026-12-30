import Foundation
import Testing
@testable import MarginLogic

// A simulator with the levers LivedMonthTests leaves out: typed and hand-raised fund balances,
// rollovers, tax set aside from Gross, tax-planner payments, a steady paycheck, plan edits, pay in the last
// five days, and months with no pay at all.
//
// Money is modelled as real pots: a spending account plus one genuine pot per fund and the tax reserve.
// Moving money into a pot is not a ledger entry (the app models it as an allocation or a typed balance), so
// the ledger alone can't tell a transfer from an ordinary day — which is what the carry logic has to get right.
//
// Every event carries a date and is executed in date order, so the spending account is never below zero and
// nothing was "paid some other way".

struct PotRng: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

func cents(_ v: Double) -> Double { (v * 100).rounded() / 100 }

/// One thing that happens on a day, in the order things happen within it.
struct PotEvent {
    var date: Date
    /// 0 money in, 1 transfers to a pot, 2 purchases, 3 balance typed.
    var rank: Int
    var run: (inout PotWorld) -> Void
}

struct PotWorld {
    var rng: PotRng
    /// The personal account: every dollar the person really has.
    var account = 0.0
    /// The earmarked part of it, by line name (a sinking fund is an envelope inside the account).
    var pot: [String: Double] = [:]
    var entries: [LedgerEntry] = []
    var assigned: [NetAssigned] = []
    var moved: [NetAssigned] = []
    var rolled: [NetAssigned] = []
    var setAside: [String: Double] = [:]
    var taxPaid: [(date: Date, amount: Double, fromReserve: Double)] = []
    var balances: [String: Double] = [:]
    var balancesAt: [String: Date] = [:]
    var fundPaid: [String: [String: Double]] = [:]
    /// The spending account and every pot at the first moment of each month, by month key.
    var atMonthStart: [String: (spend: Double, pots: Double)] = [:]
    /// Net received in each month, for Assign Net.
    var receivedIn: [String: Double] = [:]
    /// For someone who pays themselves a steady wage: every Net lands here instead of the spending account.
    var usesBuffer = false
    var buffer = 0.0
    var spentOn: [String: Double] = [:]

    mutating func roll(_ r: ClosedRange<Int>) -> Double { Double(Int.random(in: r, using: &rng)) }
    mutating func chance(_ p: Int) -> Bool { Int.random(in: 0..<100, using: &rng) < p }

    mutating func snapshot(_ key: String) { atMonthStart[key] = (cents(account + buffer), cents(pot.values.reduce(0, +))) }

    /// Cash in the account that isn't earmarked for a fund or the reserve.
    var free: Double { cents(account - pot.values.reduce(0, +)) }

    mutating func pay(_ amount: Double, _ date: Date, key: String) {
        guard amount > 0.005 else { return }
        if usesBuffer { buffer += cents(amount) } else { account += cents(amount) }
        entries.append(rN(cents(amount), date)); receivedIn[key, default: 0] += cents(amount)
    }
    /// The monthly wage moving from the income buffer into the spending account.
    @discardableResult mutating func takePaycheck(_ amount: Double) -> Double {
        let real = cents(min(amount, buffer))
        guard real > 0.005 else { return 0 }
        buffer -= real; account += real; return real
    }
    /// Earmarks money for a fund. Only cash that isn't already earmarked can be: no real money moves.
    @discardableResult mutating func toPot(_ name: String, _ amount: Double) -> Double {
        let real = cents(min(amount, free))
        guard real > 0.005 else { return 0 }
        pot[name, default: 0] += real; return real
    }
    /// Tax set aside from a job's Gross: it arrives from the business, already earmarked.
    mutating func setAsideFromGross(_ amount: Double, key: String) {
        guard amount > 0.005 else { return }
        account += cents(amount); pot["Tax reserve", default: 0] += cents(amount); setAside[key, default: 0] += cents(amount)
    }
    /// A purchase. Money set aside for a fund is never raided for something else, so an ordinary purchase can
    /// only use cash that isn't earmarked; a fund's own purchase draws its envelope down first.
    @discardableResult mutating func buy(_ amount: Double, _ category: String, _ date: Date, isPot: Bool) -> Double {
        let real = cents(min(amount, isPot ? (pot[category] ?? 0) + free : free))
        guard real > 0.005 else { return 0 }
        account -= real
        if isPot { pot[category, default: 0] = max(0, (pot[category] ?? 0) - real) }
        entries.append(rS(real, category, date)); spentOn[category, default: 0] += real; return real
    }
    mutating func giveBack(_ amount: Double, _ category: String, _ date: Date, isPot: Bool) {
        guard amount > 0.005 else { return }
        account += cents(amount)
        if isPot { pot[category, default: 0] += cents(amount) }
        entries.append(rS(-cents(amount), category, date))
    }
    /// A tax payment from the planner: `fromReserve` of it draws the reserve down, the rest comes from free cash.
    mutating func payTax(_ amount: Double, fromReserve: Double, _ date: Date) {
        let reserve = cents(min(min(fromReserve, amount), pot["Tax reserve"] ?? 0))
        let rest = cents(min(amount - reserve, free))
        guard reserve + rest > 0.005 else { return }
        account -= reserve + rest
        pot["Tax reserve", default: 0] -= reserve
        taxPaid.append((date, cents(reserve + rest), reserve))
    }
    /// The person types what the fund really holds, recording what the balance came down by, as the app does. Everything in it came
    /// from Net recorded here, and they say so when asked, as far as the app lets them.
    mutating func typeBalance(_ name: String, _ date: Date, plan: [PlanLine], calendar: Calendar = rc) {
        let old: Double? = balances[name] ?? 0, now = cents(pot[name] ?? 0)
        if let old, now > old + 0.005 {
            let facts = PlanFacts(plan: plan, entries: entries, assigned: assigned, setAside: setAside, balances: balances, balancesAt: balancesAt, fundPaid: fundPaid,
                                 moved: moved, taxPaid: taxPaid, rolled: rolled, now: date)
            let key = calendar.monthKey(for: date), mine = assigned.filter { $0.month == key && $0.target == name }.reduce(0) { $0 + $1.amount }
            let unshown = FundBalance.unshown(old, held: facts.carry.held[name] ?? 0, given: mine, entries: entries.filter { $0.isPersonalExpense && $0.category == name }, now: date, calendar: calendar)
            let amount = cents(max(0, min(now - old - unshown, facts.leftToAssign)))
            let given = assigned.filter { $0.month == key && $0.kind == AllocationTarget.Kind.fund.rawValue && $0.target == name }.reduce(0) { $0 + $1.amount }
            let planned = cents(min(amount, max(0, (plan.first { $0.name == name }?.monthlyLimit ?? 0) - given)))
            if planned > 0.005 { assigned.append(NetAssigned(month: key, target: name, kind: AllocationTarget.Kind.fund.rawValue, amount: planned, date: date)) }
            if amount - planned > 0.005 { assigned.append(NetAssigned(month: key, target: name, kind: AllocationTarget.Kind.extra.rawValue, amount: cents(amount - planned), date: date)) }
        }
        balances[name] = now
        if let typed = FundBalance.typed(now, was: old, entries: entries.filter { $0.isPersonalExpense && $0.category == name }, paid: fundPaid[name] ?? [:], asOf: balancesAt[name], now: date, calendar: calendar) {
            fundPaid[name] = typed.paid; balancesAt[name] = typed.asOf
        }
    }
}

struct PotLevers {
    var typedBalances = false
    /// Raises a fund's balance by hand with money that really is there, saying it came from Net.
    var handRaise = false
    var rollovers = false
    var grossTax = false
    var taxPlannerPayments = false
    var paycheck = false
    var planEdits = false
    var latePay = false
    var dryMonths = false
    var refunds = true
    var prepay = true
    var overspend = true
    var assigns = true
    var busyCurrentMonth = false
    /// Today is one of the last days of the month.
    var monthEnd = false
    /// Today is 1 January, with December behind it.
    var newYear = false
    /// This month's pay falls short of the plan, so Safe to Spend has to hold money back.
    var tightCurrentMonth = false
}

@Suite struct PotSimulatorTests {

    struct Finding { var kind: String; var gap: Double; var text: String }

    func run(rounds: Int, seed: UInt64, shape: PotLevers) -> (safe: Int, total: Int, worst: Double, found: [Finding]) {
        var safe = 0, total = 0, worst = 0.0, found: [Finding] = []
        for round in 0..<rounds {
            var w = PotWorld(rng: PotRng(s: seed &+ UInt64(round) &* 0x9E3779B97F4A7C15 | 1))
            let rent = w.roll(600...2000), power = w.roll(60...300), food = w.roll(300...1000), fun = w.roll(50...350)
            let carPlan = w.roll(50...400), taxPlan = w.roll(0...600)
            let rentDue = Int(w.roll(1...28)), powerDue = Int(w.roll(5...27))
            var plan = [PlanLine(name: "Rent", monthlyLimit: rent, isFlexible: false, dueDay: rentDue),
                        PlanLine(name: "Power", monthlyLimit: power, isFlexible: false, dueDay: powerDue),
                        PlanLine(name: "Food", monthlyLimit: food, isFlexible: true),
                        PlanLine(name: "Fun", monthlyLimit: fun, isFlexible: true),
                        PlanLine(name: "Car fund", monthlyLimit: carPlan, isFlexible: false, isFund: true)]
            if taxPlan > 0 { plan.append(PlanLine(name: "Tax reserve", monthlyLimit: taxPlan, isFlexible: false)) }
            let potNames = Set(plan.filter { $0.isFund || $0.name == "Tax reserve" }.map(\.name))
            let months = Int(w.roll(1...4))
            let today = shape.newYear ? 1 : shape.monthEnd ? Int(w.roll(26...31)) : Int(w.roll(1...28))
            let now = shape.newYear ? rD(2027, 1, 1) : rD(2026, 12, today)
            let start = rc.startOfMonth(for: now)
            var paycheck = 0.0
            let chosenPaycheck = shape.paycheck ? cents(w.roll(5...25) * 100) : 0
            w.usesBuffer = shape.paycheck

            // An opening float, so early bills are payable.
            let float = w.roll(0...3) * 500
            w.pay(float, rc.date(byAdding: .day, value: -1, to: rc.date(byAdding: .month, value: -months, to: start)!)!.addingTimeInterval(12 * 3600), key: "float")

            func live(_ monthStart: Date, isCurrent: Bool) {
                let days = rc.range(of: .day, in: .month, for: monthStart)!.count
                func day(_ n: Int) -> Date { rc.date(byAdding: .day, value: min(max(1, n), days) - 1, to: monthStart)!.addingTimeInterval(12 * 3600) }
                let key = rc.monthKey(for: monthStart)
                let limit = isCurrent ? today : days
                let planned = plan.reduce(0) { $0 + $1.monthlyLimit }, asPlanned = plan
                w.snapshot(key)
                var events: [PotEvent] = []

                // The steady wage moves from the buffer into the spending account on the 1st.
                if shape.paycheck {
                    events.append(PotEvent(date: day(1), rank: 0) { w in
                        let taken = w.takePaycheck(chosenPaycheck)
                        if isCurrent { paycheck = taken }
                    })
                }

                // Last month's leftover moved to the car fund, on the 1st.
                if shape.rollovers, w.chance(35) {
                    let amount = cents(w.roll(20...300))
                    let prev = rc.monthKey(for: rc.date(byAdding: .month, value: -1, to: monthStart)!)
                    events.append(PotEvent(date: day(1), rank: 1) { w in
                        // The app only offers what last month left.
                        let left = PlanFacts(plan: asPlanned, entries: w.entries, assigned: w.assigned, setAside: w.setAside, balances: w.balances, balancesAt: w.balancesAt,
                                             fundPaid: w.fundPaid, moved: w.moved, taxPaid: w.taxPaid, rolled: w.rolled, now: day(1)).carry.unspent
                        let real = w.toPot("Car fund", min(amount, left))
                        if real > 0.005 { w.balances["Car fund", default: 0] += real; w.rolled.append(NetAssigned(month: prev, target: "Car fund", kind: AllocationKinds.rollover, amount: real, date: day(1))) }
                    })
                }
                // Pay: nothing at all sometimes, else one or two transfers; sometimes only in the last five days.
                if !(shape.dryMonths && w.chance(20)) {
                    let count = w.chance(30) ? 2 : 1
                    for _ in 0..<count {
                        let when = shape.latePay && w.chance(30) ? days - Int(w.roll(0...4)) : Int(w.roll(1...days))
                        guard when <= limit, when >= 1 else { continue }
                        let range = shape.tightCurrentMonth && isCurrent ? w.roll(25...85) : w.roll(60...160)
                        let amount = cents((planned / Double(count)) * (range / 100))
                        events.append(PotEvent(date: day(when), rank: 0) { w in w.pay(amount, day(when), key: key) })
                    }
                }
                // Tax set aside from a job's Gross, which never touches the personal account.
                if shape.grossTax, taxPlan > 0, w.chance(45) {
                    let amount = cents(min(taxPlan, w.roll(50...700))), when = Int(w.roll(1...limit))
                    events.append(PotEvent(date: day(when), rank: 1) { w in w.setAsideFromGross(amount, key: key) })
                }
                // The plan's own transfers into the fund and the reserve, mid-month.
                if w.chance(70) { let when = Int(w.roll(1...limit)); events.append(PotEvent(date: day(when), rank: 1) { w in w.toPot("Car fund", carPlan) }) }
                if taxPlan > 0, w.chance(60) {
                    let when = Int(w.roll(1...limit))
                    events.append(PotEvent(date: day(when), rank: 1) { w in w.toPot("Tax reserve", max(0, taxPlan - (w.setAside[key] ?? 0))) })
                }
                // Bills, sometimes a little over, sometimes paid ahead for next month too.
                for bill in plan where bill.dueDay != nil {
                    guard let due = bill.dueDay else { continue }
                    let over = shape.overspend && w.chance(20) ? w.roll(10...300) : 0
                    let when = min(due, days)
                    if when <= limit { events.append(PotEvent(date: day(when), rank: 2) { w in w.buy(bill.monthlyLimit + over, bill.name, day(when), isPot: false) }) }
                    if shape.prepay, w.chance(15), days - 3 <= limit {
                        let early = max(1, min(days, days - Int(w.roll(0...5))))
                        events.append(PotEvent(date: day(early), rank: 2) { w in w.buy(bill.monthlyLimit, bill.name, day(early), isPot: false) })
                    }
                }
                // Everyday spending across the month.
                let everyday = plan.filter(\.isFlexible).reduce(0) { $0 + $1.monthlyLimit }
                let share = shape.overspend ? w.roll(40...150) / 100 : w.roll(40...100) / 100
                let target = everyday * share * (isCurrent ? Double(today) / Double(days) : 1)
                let slices = Int(w.roll(1...4))
                for _ in 0..<slices {
                    let when = Int(w.roll(1...limit)), amount = cents(target / Double(slices)), what = w.chance(50) ? "Food" : "Fun"
                    events.append(PotEvent(date: day(when), rank: 2) { w in w.buy(amount, what, day(when), isPot: false) })
                }
                // A fund purchase now and then.
                if w.chance(shape.busyCurrentMonth && isCurrent ? 70 : 25) {
                    let when = Int(w.roll(1...limit)), amount = w.roll(50...2000)
                    events.append(PotEvent(date: day(when), rank: 2) { w in w.buy(amount, "Car fund", day(when), isPot: true) })
                }
                if taxPlan > 0, w.chance(shape.busyCurrentMonth && isCurrent ? 40 : 12) {
                    let when = Int(w.roll(1...limit)), amount = w.roll(50...2500)
                    events.append(PotEvent(date: day(when), rank: 2) { w in w.buy(amount, "Tax reserve", day(when), isPot: true) })
                }
                // A tax payment made through the planner rather than as an expense.
                // Always marked as coming from the reserve: one that isn't is disclosed as changing nothing.
                if shape.taxPlannerPayments, taxPlan > 0, w.chance(20) {
                    let amount = w.roll(100...2000), when = Int(w.roll(1...limit))
                    events.append(PotEvent(date: day(when), rank: 2) { w in
                        guard (w.pot["Tax reserve"] ?? 0) > 0.005 else { return }
                        w.payTax(amount, fromReserve: amount, day(when))
                    })
                }
                // A refund of something earlier.
                if shape.refunds, w.chance(18) {
                    let when = Int(w.roll(1...limit)), amount = w.roll(10...400)
                    events.append(PotEvent(date: day(when), rank: 0) { w in
                        guard let victim = w.entries.filter({ !$0.isIncome && $0.amount > 0 && $0.date <= day(when) }).last else { return }
                        w.giveBack(min(victim.amount, amount), victim.category, day(when), isPot: potNames.contains(victim.category))
                    })
                }
                // Typing the fund's balance.
                if shape.typedBalances, w.chance(45) {
                    let when = Int(w.roll(1...limit))
                    events.append(PotEvent(date: day(when), rank: 3) { w in w.typeBalance("Car fund", day(when), plan: asPlanned) })
                }
                // Money already in the account moved to the fund by hand, declared as coming from Net.
                if shape.handRaise, w.chance(20) {
                    let when = Int(w.roll(1...limit)), amount = cents(w.roll(20...400))
                    events.append(PotEvent(date: day(when), rank: 1) { w in
                        if w.toPot("Car fund", amount) > 0.005 { w.typeBalance("Car fund", day(when), plan: asPlanned) }
                    })
                }

                // Run the month in date order, so the account is never below zero.
                for event in events.sorted(by: { ($0.date, $0.rank) < ($1.date, $1.rank) }) { event.run(&w) }

                // Assign Net, as the screen suggests it, once the month's pay is known.
                let received = w.receivedIn[key] ?? 0
                if shape.assigns, received > 0.005, w.chance(70) {
                    let spentHere = Dictionary(uniqueKeysWithValues: plan.map { line in
                        (line.name, w.entries.filter { $0.isPersonalExpense && $0.category == line.name && rc.isSameMonth($0.date, monthStart) }.total)
                    })
                    let already = w.assigned.filter { $0.month == key }
                    let targets = NetAllocator.targets(lines: plan, taxLineName: "Tax reserve", assigned: Dictionary(already.filter { $0.kind != AllocationTarget.Kind.extra.rawValue }.map { ($0.target, $0.amount) }, uniquingKeysWith: +), spent: spentHere)
                    let part = w.chance(70) ? 1.0 : w.roll(30...90) / 100
                    for line in NetAllocator.suggest(amount: max(0, received * part - already.reduce(0) { $0 + $1.amount }), targets: targets, now: day(min(limit, days)), nextIncome: nil,
                                                     surplusTarget: w.chance(40) ? "Car fund" : nil, calendar: rc) {
                        w.assigned.append(NetAssigned(month: key, target: line.name, kind: line.kind.rawValue, amount: cents(line.amount), date: day(min(limit, days))))
                        if line.name == "Car fund" { w.balances["Car fund", default: 0] += cents(line.amount) }       // `addToFundOrGoal`
                    }
                }
                // A plan edit part-way through: the everyday lines change.
                if shape.planEdits, isCurrent, w.chance(30) {
                    for index in plan.indices where plan[index].isFlexible {
                        plan[index].monthlyLimit = cents(max(0, plan[index].monthlyLimit * (w.roll(50...150) / 100)))
                    }
                }

            }

            for back in stride(from: months, through: 1, by: -1) { live(rc.date(byAdding: .month, value: -back, to: start)!, isCurrent: false) }
            live(start, isCurrent: true)

            // Never below zero by construction; a round that still manages it is thrown away.
            guard w.account >= -0.005, w.pot.values.allSatisfy({ $0 >= -0.005 }) else { continue }
            // Someone who has never recorded any Net is judged by the plan alone, which is a documented case.
            guard w.entries.contains(where: { $0.isNet && $0.date < rc.endOfDay(for: now) }) else { continue }

            let key = rc.monthKey(for: now)
            let f = PlanFacts(plan: plan, entries: w.entries, assigned: w.assigned, setAside: w.setAside,
                              balances: w.balances, balancesAt: w.balancesAt, fundPaid: w.fundPaid, moved: w.moved,
                              taxPaid: w.taxPaid, rolled: w.rolled, paycheck: paycheck, now: now)
            // Refunds of earlier purchases recorded this month are money coming back.
            let backThisMonth = w.entries.filter { $0.isPersonalExpense && $0.amount < 0 && $0.date >= start && $0.date < rc.endOfDay(for: now) }
                .reduce(0.0) { $0 + -$1.amount }
            // Money moved into a fund during this month came from this month's pay, so it is fairly in `held`
            // even though it wasn't in the account when the month began.
            let movedInThisMonth = (w.rolled + w.moved).filter { ($0.date ?? .distantPast) >= start }.reduce(0.0) { $0 + $1.amount }
            let opening = w.atMonthStart[key] ?? (0, 0)
            // This month's set-asides arrive from the business, so they add to what the month started with.
            let startCash = cents(opening.spend + (w.setAside[key] ?? 0))
            // The income buffer is the person's money too: the app counts received Net wherever it is sitting.
            let cashNow = cents(w.account + w.buffer)

            func note(_ kind: String, _ gap: Double) {
                if kind == "SAFE" { safe += 1 } else { total += 1 }
                let isWorst = gap > (found.first { $0.kind == kind }?.gap ?? 0)
                worst = max(worst, gap)
                guard isWorst else { return }
                found.removeAll { $0.kind == kind }
                var out = "\(kind) round \(round): gap \(cents(gap))\n    NOW \(rc.dayKey(for: now)) paycheck=\(paycheck) float=\(float)\n"
                for p in plan { out += "    PLAN \(p.name)=\(p.monthlyLimit) flex=\(p.isFlexible) fund=\(p.isFund) due=\(p.dueDay ?? 0)\n" }
                for row in w.entries.sorted(by: { $0.date < $1.date }) { out += "    \(rc.dayKey(for: row.date))  \(row.isIncome ? "NET" : row.category)  \(row.amount)\n" }
                for a in w.assigned { out += "    ASSIGN \(a.month) \(a.kind) \(a.target) \(a.amount)\n" }
                for m in w.moved + w.rolled { out += "    MOVED \(m.month) \(m.target) \(m.amount)\n" }
                for (k, v) in w.setAside.sorted(by: { $0.key < $1.key }) { out += "    SETASIDE \(k) \(v)\n" }
                for t in w.taxPaid { out += "    TAXPAID \(rc.dayKey(for: t.date)) \(t.amount) reserve=\(t.fromReserve)\n" }
                for (k, v) in w.balances.sorted(by: { $0.key < $1.key }) { out += "    BALANCE \(k)=\(v) at=\(w.balancesAt[k].map { rc.dayKey(for: $0) } ?? "nil") paid=\(w.fundPaid[k] ?? [:])\n" }
                out += "    real: account=\(cashNow) pots=\(w.pot.mapValues(cents)) startCash=\(startCash) refundsBack=\(cents(backThisMonth))\n"
                out += "    carry money=\(f.carry.money) unspent=\(f.carry.unspent) held=\(f.carry.held.mapValues(cents)) paidAhead=\(f.carry.paidAhead) over=\(f.carry.over)\n"
                out += "    safeHere=\(f.safe.flexibleHere) flexLeft=\(f.safe.flexibleLeft) funding=\(String(describing: f.funding)) spokenFor=\(f.spokenFor)"
                found.append(Finding(kind: kind, gap: gap, text: out))
            }

            // 1. Safe to Spend never offers more than the money in the account.
            if f.safe.flexibleHere > cashNow + 0.05 { note("SAFE", f.safe.flexibleHere - cashNow) }
            // 2. carry's total never claims more than really was there at the start of the month, plus refunds since.
            if f.totalCash > startCash + cents(backThisMonth) + movedInThisMonth + 0.05 { note("CARRY", f.totalCash - startCash - backThisMonth - movedInThisMonth) }
        }
        return (safe, total, worst, found)
    }

    // What a person sees to spend is never more than the money in the account, in any history. The total behind it (money, funds, tax
    // reserve) is over in a few per thousand, all histories the app can't tell apart: a balance typed once after several moves, one raised
    // when nothing was left to assign, or two tax payments of the same size days apart.
    @Test(arguments: [("typed balances", PotLevers(typedBalances: true, refunds: false, prepay: false, overspend: false, assigns: false)),
                      ("rollovers", PotLevers(rollovers: true, refunds: false, prepay: false, overspend: false, assigns: false)),
                      ("tax from Gross", PotLevers(grossTax: true, refunds: false, prepay: false, overspend: false, assigns: false)),
                      ("tax planner", PotLevers(taxPlannerPayments: true, refunds: false, prepay: false, overspend: false, assigns: false)),
                      ("plan edits", PotLevers(planEdits: true, refunds: false, prepay: false, overspend: false, assigns: false)),
                      ("late pay, dry months", PotLevers(latePay: true, dryMonths: true, refunds: false, prepay: false, overspend: false, assigns: false)),
                      ("raised by hand", PotLevers(handRaise: true, refunds: false, prepay: false, overspend: false, assigns: false)),
                      ("ordinary", PotLevers()),
                      ("month end", PotLevers(typedBalances: true, rollovers: true, grossTax: true, taxPlannerPayments: true, latePay: true, dryMonths: true, monthEnd: true)),
                      ("new year", PotLevers(typedBalances: true, rollovers: true, grossTax: true, taxPlannerPayments: true, latePay: true, dryMonths: true, newYear: true)),
                      ("tight month", PotLevers(typedBalances: true, handRaise: true, rollovers: true, grossTax: true, taxPlannerPayments: true, planEdits: true, latePay: true, busyCurrentMonth: true, tightCurrentMonth: true)),
                      ("tight month, nothing typed", PotLevers(rollovers: true, grossTax: true, taxPlannerPayments: true, planEdits: true, latePay: true, dryMonths: true, busyCurrentMonth: true, tightCurrentMonth: true))])
    func neverMoreToSpendThanIsThere(_ name: String, _ levers: PotLevers) {
        let rounds = Int(ProcessInfo.processInfo.environment["SIM_ROUNDS"] ?? "") ?? 1500, r = run(rounds: rounds, seed: 0x16A1, shape: levers)
        #expect(r.safe == 0, "\(name): \(r.found.map(\.text).joined(separator: "\n\n"))")
        #expect(Double(r.total) <= Double(rounds) * 0.004, "\(name): \(r.total) of \(rounds), worst \(cents(r.worst)): \(r.found.map(\.text).joined(separator: "\n\n"))")
    }
    /// A steady paycheck is taken at its word: the buffer may hold money from before the app. So when it was really paid with what the plan
    /// had for a fund or taxes, and those are then spent too, today's amount can be too high. Rare, and kept rare.
    @Test func aSteadyPaycheckIsRarelyTooMuch() {
        let r = run(rounds: 3000, seed: 0x16AA, shape: PotLevers(typedBalances: true, handRaise: true, rollovers: true, grossTax: true, taxPlannerPayments: true, paycheck: true, planEdits: true, latePay: true, dryMonths: true, busyCurrentMonth: true))
        #expect(r.safe + r.total <= 12, "\(r.safe) to spend, \(r.total) in all, worst \(cents(r.worst)): \(r.found.map(\.text).joined(separator: "\n\n"))")
    }
}
