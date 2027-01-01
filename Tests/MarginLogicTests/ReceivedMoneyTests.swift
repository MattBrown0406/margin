import Foundation
import Testing
@testable import MarginLogic

/// "Only count revenue once it's been received."
private let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
private func d(_ y: Int, _ m: Int, _ day: Int, _ h: Int = 12) -> Date { utc.date(from: DateComponents(year: y, month: m, day: day, hour: h))! }
private func net(_ amount: Double, _ date: Date, job: UUID? = nil) -> LedgerEntry { LedgerEntry(date: date, amount: amount, category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net", jobID: job) }
private func spend(_ amount: Double, _ category: String, _ date: Date) -> LedgerEntry { LedgerEntry(date: date, amount: amount, category: category, isIncome: false, ledgerScope: "personal") }
private func job(_ net: Double, _ date: Date) -> BookedJobInfo { BookedJobInfo(id: UUID(), title: "Job", expectedDate: date, expectedGross: net * 1.6, expectedNet: net) }

private let mortgage = PlanLine(name: "Mortgage", monthlyLimit: 3000, isFlexible: false, dueDay: 3)
private let plan = [mortgage, PlanLine(name: "Food", monthlyLimit: 1500, isFlexible: true), PlanLine(name: "Fun", monthlyLimit: 500, isFlexible: true),
                    PlanLine(name: "Car fund", monthlyLimit: 500, isFlexible: false, isFund: true), PlanLine(name: "Tax reserve", monthlyLimit: 500, isFlexible: false)]
private let planned = 6000.0

/// The numbers the app works out together (`MoneyFacts`), from the same pure pieces.
private struct Facts {
    var carry: NetCarry.Carry, forecast: [ForecastMonth], safe: SafeToSpend, coverage: PlanCoverage
    init(_ entries: [LedgerEntry], booked: [BookedJobInfo] = [], assigned: [NetAssigned] = [], setAside: [String: Double] = [:], rate: Double = 0, balances: [String: Double] = [:], balancesAt: [String: Date] = [:], fundPaid: [String: [String: Double]] = [:], moved: [NetAssigned] = [], taxPaid: [(date: Date, amount: Double, fromReserve: Double)] = [], now: Date, count: Int = 6) {
        let key = utc.monthKey(for: now), end = utc.endOfDay(for: now), start = utc.startOfMonth(for: now)
        carry = NetCarry.carry(nets: entries.filter(\.isNet).map { ($0.date, $0.amount) }, entries: entries, lines: plan, assigned: assigned, taxLineName: "Tax reserve", setAside: setAside, balances: balances, balancesAt: balancesAt, fundPaid: fundPaid, moved: moved, taxPaid: taxPaid, now: now, calendar: utc)
        let mine = assigned.filter { $0.month == key }, cover = min(500, setAside[key] ?? 0)
        let spokenFor = Affordability.spokenFor(entries: entries + NetCarry.beyondReserve(taxPaid, entries: entries, lines: plan, taxLineName: "Tax reserve"), lines: plan, assigned: mine.map { ($0.target, $0.kind, $0.amount) }, taxLineName: "Tax reserve", taxFromGross: cover, held: carry.canPay, counted: carry.counted, paidAhead: carry.paidAhead, now: now, calendar: utc)
        forecast = CashFlowForecast.months(entries: entries, booked: booked, plannedMonthly: planned, now: now, count: count, carriedIn: carry.money, paidAhead: carry.paidAheadTotal,
                                           taxLine: 500, setAsideByMonth: setAside, setAsideRate: rate, spokenFor: spokenFor, calendar: utc)
        let received = entries.filter { $0.isNet && $0.date >= start && $0.date < end }.total
        let funding = FlexibleFunding.of(flexible: 2000, planned: planned - cover - carry.paidAheadTotal, inHand: received + carry.money - spokenFor.saved, overspent: spokenFor.overspent, saved: spokenFor.saved, unspent: carry.unspent,
                                         assigned: mine.filter { $0.kind == "flexible" }.reduce(0) { $0 + $1.amount }, elsewhere: spokenFor.elsewhere)
        safe = SafeToSpend.compute(entries: entries, lines: plan, funding: funding, now: now, calendar: utc)
        coverage = PlanCoverage.compute(months: forecast, lines: plan, taxLineName: "Tax reserve", paidAhead: carry.paidAhead, now: now, calendar: utc)
    }
    func afford(_ amount: Double, _ month: Date, now: Date) -> AffordabilityVerdict { Affordability.evaluate(amount: amount, in: month, now: now, safe: safe, forecast: forecast, calendar: utc) }
}

private struct Dice: RandomNumberGenerator { var state: UInt64; mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state ^ (state >> 29) } }
/// Half a year of pay, spending and assignments up to `now`.
private func ledger(_ dice: inout Dice, now: Date) -> (entries: [LedgerEntry], assigned: [NetAssigned]) {
    var entries: [LedgerEntry] = [], assigned: [NetAssigned] = []
    for back in 0..<180 {
        let day = utc.date(byAdding: .day, value: -back, to: now)!
        if Int.random(in: 0..<18, using: &dice) == 0 { entries.append(net(Double(Int.random(in: 500...9000, using: &dice)), day)) }
        if Int.random(in: 0..<4, using: &dice) == 0 { entries.append(spend(Double(Int.random(in: 5...400, using: &dice)), ["Food", "Fun", "Gone", "Car fund", "Tax reserve"].randomElement(using: &dice)!, day)) }
        if utc.component(.day, from: day) == 3 { entries.append(spend(3000, "Mortgage", day)) }
        if Int.random(in: 0..<45, using: &dice) == 0 {
            let kind = [("Mortgage", "bill"), ("Car fund", "fund"), ("Peace", "extra"), (NetAllocator.flexibleName, "flexible")].randomElement(using: &dice)!
            assigned.append(NetAssigned(month: utc.monthKey(for: day), target: kind.0, kind: kind.1, amount: Double(Int.random(in: 100...2000, using: &dice))))
        }
    }
    return (entries, assigned)
}

@Suite struct ReceivedMoneyTests {
    @Test func bookedAndScheduledPayNeverChangeANumberOrAVerdict() {
        var dice = Dice(state: 7)
        for round in 0..<300 {
            let now = d(2026, 12, 1 + round % 31), (entries, assigned) = ledger(&dice, now: now)
            let booked = (0..<4).map { _ in job(Double(Int.random(in: 1000...20_000, using: &dice)), utc.date(byAdding: .day, value: Int.random(in: -50...150, using: &dice), to: now)!) }
            let scheduled = [net(9000, utc.date(byAdding: .day, value: 1, to: now)!), net(7000, utc.date(byAdding: .day, value: 40, to: now)!)]
            let plain = Facts(entries, assigned: assigned, now: now), hopeful = Facts(entries + scheduled, booked: booked, assigned: assigned, rate: 0.3, now: now)
            #expect(plain.carry == hopeful.carry && plain.safe == hopeful.safe && plain.coverage == hopeful.coverage)
            #expect(plain.forecast.map { [$0.gap, $0.cumulative, $0.stillNeeded, $0.planned, $0.inHand] } == hopeful.forecast.map { [$0.gap, $0.cumulative, $0.stillNeeded, $0.planned, $0.inHand] })
            for away in 0..<4 {
                let month = utc.date(byAdding: .month, value: away, to: now)!, amount = Double(Int.random(in: 10...4000, using: &dice))
                let a = plain.afford(amount, month, now: now), b = hopeful.afford(amount, month, now: now)
                #expect(a.level == b.level && a.headline == b.headline && a.newDailyAllowance == b.newDailyAllowance && a.fitsInMonth == b.fitsInMonth && a.suggestedMonthlySetAside == b.suggestedMonthlySetAside)
                #expect(a.fitsIfBookedPays == nil && Array(b.details.prefix(a.details.count)) == a.details)      // booked work only ever adds a note
            }
        }
    }

    @Test func aDollarIsNeverCountedInTwoMonths() {
        var dice = Dice(state: 11)
        for round in 0..<500 {
            let now = d(2026, 12, 1 + round % 31), (entries, assigned) = ledger(&dice, now: now), start = d(2026, 12, 1, 0)
            let facts = Facts(entries, assigned: assigned, now: now)
            // Follow the money itself: what's in the account when December starts, spending taking it out day by day (never below
            // zero: anything more was paid some other way), and savings leaving at the end of their month.
            var balance = 0.0, fund = 0.0
            for month in stride(from: -7, through: -1, by: 1).map({ utc.date(byAdding: .month, value: $0, to: start)! }) {
                let mine = entries.filter { utc.isSameMonth($0.date, month) }.sorted { ($0.date, $0.isNet ? 0 : 1) < ($1.date, $1.isNet ? 0 : 1) }
                // What was assigned to the car fund this month can pay for it from the start of the month.
                let toFund = min(balance + mine.filter(\.isNet).total, assigned.filter { $0.month == utc.monthKey(for: month) && $0.kind == "fund" }.reduce(0) { $0 + $1.amount })
                fund += toFund
                for entry in mine {
                    let own = entry.category == "Car fund" ? min(fund, entry.amount) : 0; fund -= own
                    balance = entry.isNet ? balance + entry.amount : max(0, balance - entry.amount + own)
                }
                balance = max(0, balance - assigned.filter { $0.month == utc.monthKey(for: month) && ["fund", "extra"].contains($0.kind) }.reduce(0) { $0 + $1.amount })
            }
            #expect(facts.carry.money >= 0 && facts.carry.money + facts.carry.unspent <= balance + 0.02)
            // Across the months ahead, what's covered adds up to no more than what's here.
            let covered = facts.forecast.reduce(0) { $0 + $1.covered }
            #expect(covered <= facts.forecast[0].inHand + 0.01)
            #expect(facts.safe.safeToday <= facts.safe.flexibleHere + 0.001)
        }
    }

    /// Someone whose real money is known to the cent: what's carried, and what funds can pay for, is never more than what's there.
    /// Funds may have held money before; the plan's amount goes in with Assign Net, by hand on the fund's own balance, or not at all;
    /// the balance is lowered after a purchase or forgotten; purchases are refunded months later; taxes are paid from the reserve.
    @Test func carriedMoneyIsNeverMoreThanTheCashThatIsReallyThere() {
        var dice = Dice(state: 5), carried = 0
        for round in 0..<3000 {
            func roll(_ range: ClosedRange<Int>) -> Double { Double(Int.random(in: range, using: &dice)) }
            func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &dice) < percent }
            var checking = 0.0, fund = chance(50) ? roll(0...5000) : 0, reserve = 0.0, shown = fund, adjustment = chance(20) ? roll(0...3000) : 0
            reserve = adjustment
            var entries: [LedgerEntry] = [], assigned: [NetAssigned] = [], setAside: [String: Double] = [:], taxPaid: [(date: Date, amount: Double, fromReserve: Double)] = []
            var bought: [(amount: Double, category: String, fromFund: Double, fromReserve: Double)] = []
            let habit = Int.random(in: 0..<3, using: &dice), lowers = chance(50), months = Int.random(in: 1...8, using: &dice), size = [500, 3000, 9000][round % 3]
            func buy(_ amount: Double, _ category: String, _ date: Date) {
                let ownFund = category == "Car fund" ? min(fund, amount) : 0, ownReserve = category == "Tax reserve" ? min(reserve, amount) : 0
                guard amount - ownFund - ownReserve <= checking else { return }
                fund -= ownFund; reserve -= ownReserve; checking -= amount - ownFund - ownReserve
                if lowers { shown = max(0, shown - ownFund) }
                entries.append(spend(amount, category, date)); bought.append((amount, category, ownFund, ownReserve))
            }
            // This month (`back` 0): only refunds and tax payments, which change what's here from earlier.
            for back in stride(from: months, through: 0, by: -1) {
                let start = utc.date(byAdding: .month, value: -back, to: d(2026, 12, 1, 0))!, key = utc.monthKey(for: start)
                for day in 1...(back == 0 ? 14 : 28) {
                    let date = utc.date(byAdding: .hour, value: (day - 1) * 24 + 12, to: start)!
                    if back > 0 {
                        if chance(6) || (back == months && day == 1) { let pay = roll(500...12_000); checking += pay; entries.append(net(pay, date)) }
                        if chance(3) { let tax = roll(100...2500); reserve += tax; setAside[key, default: 0] += tax }
                        if day == 3 { buy(3000, "Mortgage", date) }
                        if chance(12) { buy(roll(5...size), ["Food", "Fun", "Gone", "Car fund", "Tax reserve"].randomElement(using: &dice)!, date) }
                        if day == 10 {
                            let amount = min(checking, 500), extra = chance(20) ? min(checking - amount, roll(0...2000)) : 0
                            checking -= extra; if extra > 0 { assigned.append(NetAssigned(month: key, target: "Peace", kind: "extra", amount: extra)) }
                            if amount > 0, habit < 2 { checking -= amount; fund += amount; shown += amount; if habit == 0 { assigned.append(NetAssigned(month: key, target: "Car fund", kind: "fund", amount: amount)) } }
                            if chance(15) { let more = min(checking, roll(0...800)); checking -= more; fund += more; shown += more; assigned.append(NetAssigned(month: key, target: "Car fund", kind: "extra", amount: more)) }
                            if chance(30) { let tax = min(checking, roll(0...900)); checking -= tax; reserve += tax; assigned.append(NetAssigned(month: key, target: "Tax reserve", kind: "tax", amount: tax)) }
                            if chance(15) { assigned.append(NetAssigned(month: key, target: NetAllocator.flexibleName, kind: "flexible", amount: roll(100...3000))) }
                        }
                    }
                    if chance(2) {
                        // Sometimes recorded as an expense too, like an imported one.
                        let paid = min(reserve, roll(100...3000)), amount = paid + Double(taxPaid.count) / 100 + 0.5, both = back > 0 && chance(40)
                        if !entries.contains(where: { $0.category == "Tax reserve" && abs($0.amount - amount) < 1 && abs($0.date.timeIntervalSince(date)) < 16 * 86_400 }) {
                            reserve -= paid; taxPaid.append((date, amount, paid)); if both { entries.append(spend(paid, "Tax reserve", date)) }
                        }
                    }
                    if chance(8), !bought.isEmpty {
                        let it = bought.remove(at: Int.random(in: 0..<bought.count, using: &dice))
                        fund += it.fromFund; reserve += it.fromReserve; checking += it.amount - it.fromFund - it.fromReserve
                        if lowers { shown += it.fromFund }
                        entries.append(spend(-it.amount, it.category, date))
                    }
                }
            }
            let now = d(2026, 12, 15)
            let balances = ["Car fund": shown, "Tax reserve": adjustment + setAside.values.reduce(0, +) + assigned.filter { $0.kind == "tax" }.reduce(0) { $0 + $1.amount }]
            let carry = Facts(entries, assigned: assigned, setAside: setAside, balances: balances, taxPaid: taxPaid, now: now).carry
            let counted = carry.money + carry.unspent + carry.held.values.reduce(0, +), real = checking + fund + reserve
            #expect(counted <= real + 0.05, "round \(round): \(counted) of \(real); \(carry) checking \(checking) fund \(fund) shown \(shown) reserve \(reserve) habit \(habit) lowers \(lowers) months \(months) taxPaid \(taxPaid.count)")
            if carry.money > 0 { carried += 1 }
        }
        #expect(carried > 300)
    }

    @Test func theForecastDoesNotJumpOnTheFirst() {
        // Pay that arrived before the last days of the month: tomorrow's numbers are today's, one month on.
        var dice = Dice(state: 23)
        for _ in 0..<300 {
            let last = d(2026, 11, 30, 20), first = d(2026, 12, 1, 8)
            var (entries, assigned) = ledger(&dice, now: last)
            entries.removeAll { $0.isNet && utc.component(.day, from: $0.date) > 24 }
            // Some purchases are refunded, the same month or later.
            for bought in entries where !bought.isIncome && Int.random(in: 0..<4, using: &dice) == 0 {
                let date = utc.date(byAdding: .day, value: Int.random(in: 1...70, using: &dice), to: bought.date)!
                if date <= last { entries.append(spend(-bought.amount, bought.category, date)) }
            }
            let balances = ["Car fund": Double(Int.random(in: 0...3000, using: &dice)), "Tax reserve": Double(Int.random(in: 0...3000, using: &dice))]
            let before = Facts(entries, assigned: assigned, balances: balances, now: last), after = Facts(entries, assigned: assigned, balances: balances, now: first)
            #expect(abs(max(0, before.forecast[1].covered) - after.forecast[0].covered) < 0.02, "\(before.forecast[1].covered) \(after.forecast[0].covered)")
            #expect(abs(before.forecast[2].covered - after.forecast[1].covered) < 0.02)
        }
    }

    @Test func aRepairTheFundCannotCoverIsMoneyGone() {
        // $20,000 on November 5; a $14,000 repair on the 20th.
        func november(_ category: String, _ balances: [String: Double] = [:], assigned: [NetAssigned] = []) -> Facts {
            Facts([net(20_000, d(2026, 11, 5)), spend(14_000, category, d(2026, 11, 20))], assigned: assigned, balances: balances, now: d(2026, 12, 2))
        }
        // $6,000 is left, and November's plan needed it, less the $500 it put in the fund itself.
        #expect(november("Car fund").carry.money == 500)
        #expect(november("Tax reserve").carry.money == 500)
        #expect(november("Car fund", ["Car fund": 14_000]).carry.money == 14_000)         // saved long ago: the fund paid
        #expect(november("Car fund", ["Car fund": 5000]).carry.money == 5000)             // the fund paid the $5,000 it says it has
        // Put in the fund the same month, it's counted once.
        #expect(november("Car fund", ["Car fund": 14_000], assigned: [NetAssigned(month: "2026-11", target: "Car fund", kind: "fund", amount: 14_000)]).carry.money == 500)
        // The same within the month: no verdict or coverage from money that's gone.
        let now = d(2026, 12, 20), entries = [net(20_000, d(2026, 12, 2)), spend(14_000, "Car fund", d(2026, 12, 10))]
        let gone = Facts(entries, now: now), covered = Facts(entries, balances: ["Car fund": 14_000], now: now)
        #expect(gone.afford(2000, d(2027, 2, 10), now: now).level == .notYet)
        #expect(gone.coverage.nextMonth == d(2027, 1, 1, 0) && gone.coverage.covered == 500)
        #expect(covered.afford(2000, d(2027, 2, 10), now: now).level != .notYet)
        // Refunded, it's back.
        #expect(Facts([net(20_000, d(2026, 11, 5)), spend(14_000, "Car fund", d(2026, 11, 20)), spend(-14_000, "Car fund", d(2026, 11, 25))], now: d(2026, 12, 2)).carry.money == 14_000)
    }

    @Test func aRefundMonthsLaterGivesBackWhatThePurchaseTook() {
        // $20,000 on October 5, $14,000 spent on the 20th and refunded on November 10: two months of the plan later, $8,000 is left.
        let now = d(2026, 12, 1), pay = net(20_000, d(2026, 10, 5))
        func after(_ category: String, _ refund: Double = 14_000, pay: LedgerEntry = pay, now: Date = now) -> Facts {
            Facts([pay, spend(14_000, category, d(2026, 10, 20)), spend(-refund, category, d(2026, 11, 10))], now: now)
        }
        // The part that was in October's plan comes back too: it wasn't spent after all. A fund's part goes back to the fund.
        for (category, money) in [("Gone", 8000.0), ("Food", 10_000), ("Mortgage", 11_000), ("Car fund", 8000)] { #expect(after(category).carry.money == money) }
        #expect(after("Car fund").carry.held["Car fund"] == 1000)          // not $14,000 it never held
        // The same day it arrives, and only then; the everyday budget doesn't grow by it.
        #expect(after("Food", now: d(2026, 11, 9)).carry.money == 2000 && after("Food", now: d(2026, 11, 10)).carry.money == 16_000)
        #expect(after("Food", now: d(2026, 11, 10)).safe.flexibleLeft == 2000)
        // Never more than this money paid: $4,000 past the plan, the $1,000 the plan would have put in the two funds, and $2,000 of everyday
        // money. The rest came from somewhere else.
        #expect(after("Gone", pay: net(10_000, d(2026, 10, 5))).carry.money == 1000 && after("Gone", pay: net(10_000, d(2026, 10, 5)), now: d(2026, 11, 10)).carry.money == 7000)
        #expect(after("Gone", 3000, now: d(2026, 11, 10)).carry.money == 3000)
    }

    @Test func aRefundIsMatchedToItsPurchase() {
        func entry(_ amount: Double, _ title: String, _ date: Date, _ category: String = "Food") -> LedgerEntry { var it = spend(amount, category, date); it.title = title; return it }
        func undoes(_ refund: LedgerEntry, _ purchases: [LedgerEntry]) -> [LedgerEntry] { ([refund] + purchases).matchingRefunds(calendar: utc).filter { $0.amount < 0 } }
        let coat = entry(200, "Macy’s", d(2026, 10, 9)), milk = entry(260, "Safeway", d(2026, 11, 3)), shoes = entry(80, "Macy’s", d(2026, 11, 4)), back = entry(-200, "MACY’S ", d(2026, 11, 8))
        #expect(undoes(back, [milk, shoes, coat]).map(\.refundOf) == [coat.date])                    // same shop, same amount
        #expect(undoes(entry(-50, "Macy’s", d(2026, 11, 8)), [milk, shoes, coat]).map(\.refundOf) == [shoes.date])      // part of the latest there
        #expect(undoes(entry(-50, "", d(2026, 11, 8)), [coat, milk]).map(\.refundOf) == [milk.date])
        #expect(undoes(back, [entry(200, "Macy’s", d(2026, 11, 9))]).map(\.refundOf) == [back.date])  // bought afterwards: not that one
        #expect(undoes(back, [entry(200, "Macy’s", d(2026, 10, 9), "Fun")]).map(\.refundOf) == [back.date])              // another category
        // Bigger than any one purchase: the latest ones together, and what's over stands alone.
        let split = undoes(entry(-400, "Macy’s", d(2026, 11, 8)), [coat, milk, shoes])
        #expect(split.map(\.amount) == [-80, -260, -60] && split.map(\.refundOf) == [shoes.date, milk.date, coat.date])
        #expect(undoes(entry(-600, "", d(2026, 11, 8)), [coat, milk]).map(\.amount) == [-260, -200, -140])
        // Rent paid twice in November: the refund is one of those, though December's has been paid since.
        let rent = [d(2026, 11, 5), d(2026, 11, 20), d(2026, 12, 3)].map { entry(1000, "Rent", $0, "Mortgage") }
        #expect(undoes(entry(-1000, "Rent", d(2026, 12, 10), "Mortgage"), rent).map(\.refundOf) == [d(2026, 11, 20)])
        // One purchase can't be refunded twice.
        let twice = [coat, back, entry(-200, "Macy’s", d(2026, 11, 12))].matchingRefunds(calendar: utc)
        #expect(twice.map(\.refundOf) == [nil, coat.date, d(2026, 11, 12)] && twice.matchingRefunds(calendar: utc) == twice)
    }

    @Test func aRefundGivesBackWhatTheFundsLostToThePurchase() {
        // $2,000 a month against rent, food and a $500 car fund, spent to the dollar; $400 or $900 over on food in October, returned in December.
        let lines = [PlanLine(name: "Rent", monthlyLimit: 1000, isFlexible: false, dueDay: 1), PlanLine(name: "Food", monthlyLimit: 500, isFlexible: true), PlanLine(name: "Car fund", monthlyLimit: 500, isFlexible: false, isFund: true)]
        let months = (9...11).flatMap { [net(2000, d(2026, $0, 1)), spend(1000, "Rent", d(2026, $0, 2)), spend(500, "Food", d(2026, $0, 20))] }
        func counted(_ more: [LedgerEntry]) -> Double {
            let entries = months + more, carry = NetCarry.carry(nets: entries.filter(\.isNet).map { ($0.date, $0.amount) }, entries: entries, lines: lines, assigned: [], taxLineName: "", now: d(2026, 12, 10), calendar: utc)
            return carry.money + carry.unspent + carry.held.values.reduce(0, +)
        }
        #expect(counted([]) == 1500)
        for over in [400.0, 900] {
            let bought = spend(over, "Food", d(2026, 10, 21))
            #expect(counted([bought]) == 1500 - over)
            #expect(counted([bought, spend(-over, "Food", d(2026, 12, 5))]) == 1500 && counted([bought, spend(-over, "Food", d(2026, 11, 25))]) == 1500)
        }
    }

    @Test func netPromisedPastALineIsNotFreeForTheNextMonth() {
        let entries = [net(4648, d(2026, 10, 4)), net(8247, d(2026, 10, 11)), spend(3000, "Mortgage", d(2026, 11, 3))]
        let assigned = [1739, 1653].map { NetAssigned(month: "2026-11", target: NetAllocator.flexibleName, kind: "flexible", amount: $0) }
        #expect(Facts(entries, assigned: assigned, now: d(2026, 11, 30, 20)).forecast[1].covered <= 0)
        #expect(Facts(entries, assigned: assigned, now: d(2026, 12, 1, 8)).carry.money == 0)
        // Spending what was promised counts once.
        let bill = [NetAssigned(month: "2026-11", target: "Mortgage", kind: "bill", amount: 3400)]
        #expect(Facts([net(9000, d(2026, 11, 2)), spend(3400, "Mortgage", d(2026, 11, 3))], assigned: bill, now: d(2026, 11, 30)).forecast[1].covered == 2600)
    }

    @Test func aFundsBalanceIsNotCountedOnTopOfWhatThePlanPutIn() {
        // Four months at $10,000. Every month the plan's $500 was added to the fund by hand, so it says $2,000: a $4,000 repair takes the rest from Net.
        let pay = (8...11).map { net(10_000, d(2026, $0, 2)) }, repair = spend(4000, "Car fund", d(2026, 11, 20)), now = d(2026, 12, 1)
        #expect(Facts(pay + [repair], balances: ["Car fund": 2000], now: now).carry.money == 14_000)
        // Lowered to nothing after the repair, or never kept up at all: what the plan put in still counts, once.
        #expect(Facts(pay + [repair], balances: ["Car fund": 0], now: now).carry.money == 14_000)
        #expect(Facts(pay, balances: ["Car fund": 1200], now: now).carry.held["Car fund"] == 2000)
        #expect(Facts(pay, balances: ["Car fund": 9000], now: now).carry.held["Car fund"] == 9000)
    }

    @Test func taxPaidFromTheReserveCannotPayForAnythingElse() {
        // $5,000 set aside in September; $4,000 of tax paid from it in October, recorded in the tax planner. Then a $3,000 bill on the tax line.
        let pay = (9...11).map { net(8000, d(2026, $0, 2)) }, tax = [(date: d(2026, 10, 15), amount: 4000.0, fromReserve: 4000.0)]
        func after(_ entries: [LedgerEntry]) -> NetCarry.Carry { Facts(pay + entries, setAside: ["2026-09": 5000], balances: ["Tax reserve": 5000], taxPaid: tax, now: d(2026, 12, 1)).carry }
        let bill = spend(3000, "Tax reserve", d(2026, 11, 12))
        #expect(after([]).held["Tax reserve"] == 2000)                     // $1,000 left and two months of the plan
        #expect(after([bill]).money == after([]).money - 1000)
        // The same payment recorded as an expense too (an imported one, say) counts once.
        #expect(after([spend(4000, "Tax reserve", d(2026, 10, 17))]) .held["Tax reserve"] == 2000)
        #expect(after([spend(4000, "Tax reserve", d(2026, 10, 17))]).money == after([]).money)
    }

    @Test func aBalanceKeptByHandUsesUpALeanMonth() {
        // $500 a month put in a fund by hand. October: $6,000 in, $1,000 out. November: no pay, $4,000 out. The account is empty: only the fund's $1,000 is left.
        let lines = [PlanLine(name: "Mortgage", monthlyLimit: 1000, isFlexible: false, dueDay: 9), PlanLine(name: "Food", monthlyLimit: 1000, isFlexible: true),
                     PlanLine(name: "Vacation", monthlyLimit: 500, isFlexible: false, isFund: true), PlanLine(name: "Tax reserve", monthlyLimit: 500, isFlexible: false)]
        let entries = [spend(1000, "Mortgage", d(2026, 10, 9)), spend(1000, "Mortgage", d(2026, 11, 9)), spend(3000, "Food", d(2026, 11, 10))]
        let carry = NetCarry.carry(nets: [(d(2026, 10, 2), 6000)], entries: entries, lines: lines, assigned: [], taxLineName: "Tax reserve", balances: ["Vacation": 1000], now: d(2026, 12, 1), calendar: utc)
        #expect(carry.money + carry.unspent + carry.held.values.reduce(0, +) == 1000)
    }

    @Test func taxPaidLongAgoIsStillGone() {
        // $500 a month set aside for two years; $5,000 of the $5,500 there by then paid 14 months ago, as an expense, in the tax planner, or both.
        var setAside: [String: Double] = [:], pay: [LedgerEntry] = []
        for back in 1...24 { let month = utc.date(byAdding: .month, value: -back, to: d(2026, 12, 5))!; setAside[utc.monthKey(for: month)] = 500; pay.append(net(1500, month)) }
        let expense = [spend(5000, "Tax reserve", d(2025, 10, 15))], planner = [(date: d(2025, 10, 12), amount: 5000.0, fromReserve: 5000.0)]
        for (more, paid) in [(expense, []), ([], planner), (expense, planner)] {
            #expect(Facts(pay + more, setAside: setAside, balances: ["Tax reserve": 12_000], taxPaid: paid, now: d(2026, 12, 10)).carry.held["Tax reserve"] == 7000)
        }
    }

    @Test func moneyMovedToAFundIsNotLeftToAssignOnceRecorded() {
        // $20,000 in, $5,000 spent, $10,000 moved to the car fund by raising its balance: $500 for the plan, $9,500 extra.
        let entries = [net(20_000, d(2026, 11, 5)), spend(3000, "Mortgage", d(2026, 11, 3)), spend(2000, "Food", d(2026, 11, 9))]
        let assigned = [NetAssigned(month: "2026-11", target: "Car fund", kind: "fund", amount: 500), NetAssigned(month: "2026-11", target: "Car fund", kind: "extra", amount: 9500)]
        let carry = Facts(entries, assigned: assigned, balances: ["Car fund": 10_000], now: d(2026, 12, 1)).carry
        #expect(carry.money == 4500 && carry.held["Car fund"] == 10_000 && carry.held["Tax reserve"] == 500)
    }

    @Test func aTypedBalanceIsWhatTheFundHolds() {
        // $9,000 a month against a $6,000 plan, $500 of it to the car fund, which had $5,000. A $1,800 repair on November 20 leaves $4,200.
        let pay = [net(9000, d(2026, 10, 2)), net(9000, d(2026, 11, 2))], repair = spend(1800, "Car fund", d(2026, 11, 20))
        let assigned = ["2026-10", "2026-11"].map { NetAssigned(month: $0, target: "Car fund", kind: "fund", amount: 500) }
        func after(_ balance: Double, typed: Date?, paid: [String: Double] = ["2026-11": 1800], _ more: [LedgerEntry] = [], now: Date = d(2026, 12, 5)) -> NetCarry.Carry {
            Facts(pay + [repair] + more, assigned: assigned, balances: ["Car fund": balance], balancesAt: typed.map { ["Car fund": $0] } ?? [:], fundPaid: typed == nil ? [:] : ["Car fund": paid], now: now).carry
        }
        let day = d(2026, 11, 21, 0)
        #expect(after(4200, typed: day).held["Car fund"] == 4200)            // not 4,200 less the repair again
        #expect(after(6000, typed: nil).held["Car fund"] == 4200)            // never typed since: still to come off
        #expect(after(4200, typed: day).money == after(6000, typed: nil).money && after(4200, typed: day).money == 6000)
        // Later purchases come off a typed balance, this month's not until they're weighed against the plan; refunds go back on.
        #expect(after(4200, typed: day, [spend(700, "Car fund", d(2026, 11, 25))]).held["Car fund"] == 3500)
        #expect(after(4200, typed: day, [spend(700, "Car fund", d(2026, 12, 3))]).held["Car fund"] == 4200)
        #expect(after(3500, typed: d(2026, 12, 4, 0), paid: ["2026-11": 1800, "2026-12": 700], [spend(700, "Car fund", d(2026, 12, 3))]).held["Car fund"] == 4200)
        #expect(after(4200, typed: day, [spend(-300, "Car fund", d(2026, 11, 28))]).held["Car fund"] == 4500)
        // The fund had only the $1,000 put in since October: Net paid the other $800.
        #expect(after(0, typed: day, paid: ["2026-11": 1000]).money == 5200 && after(0, typed: day, paid: ["2026-11": 1000]).held["Car fund"] == 0)
        // A $12,000 roof from a $14,600 fund.
        #expect(Facts(pay + [spend(12_000, "Car fund", d(2026, 11, 20))], assigned: assigned, balances: ["Car fund": 2600], balancesAt: ["Car fund": day], fundPaid: ["Car fund": ["2026-11": 12_000]], now: d(2026, 12, 5)).carry.held["Car fund"] == 2600)
    }

    @Test func aFundPaysOnlyWhileItHoldsSomething() {
        // $700 in the car fund; a $1,200 repair empties it. A $250 expense comes on December 6, and $400 is put back.
        let pay = [net(9000, d(2026, 11, 2)), net(9000, d(2026, 12, 2)), net(9000, d(2027, 1, 2))], repair = spend(1200, "Car fund", d(2026, 11, 20)), expense = spend(250, "Car fund", d(2026, 12, 6))
        func carry(_ month: Int, _ day: Int, _ spending: [LedgerEntry]) -> NetCarry.Carry {
            let back = month == 1 ? d(2027, 1, day) : d(2026, month, day)
            let assigned = [NetAssigned(month: Calendar.books.monthKey(for: back), target: "Car fund", kind: "extra", amount: 400, date: back)]
            return Facts(pay + spending, assigned: assigned, balances: ["Car fund": 400], balancesAt: ["Car fund": d(2026, 11, 21, 0)], fundPaid: ["Car fund": ["2026-11": 700]], now: d(2027, 2, 5)).carry
        }
        // Put back that month, before or after, it paid: so December counted it (`Affordability.spokenFor`), and the 1st changes nothing.
        let before = carry(12, 4, [repair, expense]), after = carry(12, 14, [repair, expense])
        #expect(before == after); #expect((carry(12, 14, [repair]).held["Car fund"] ?? 0) - (after.held["Car fund"] ?? 0) == 250)
        // Put back in January, it can't have paid for December's: only the plan's $300 for that month could, and the account paid the rest.
        let big = spend(600, "Car fund", d(2026, 12, 6)), without = carry(1, 14, [repair]), with = carry(1, 14, [repair, big])
        #expect((without.held["Car fund"] ?? 0) - (with.held["Car fund"] ?? 0) == 300 && without.money - with.money == 300)
    }

    @Test func aBalanceLoweredWithNoPurchaseAddsNothing() {
        // Lowered by $600 on November 14, whether or not a purchase for it ever turns up.
        let pay = [net(9000, d(2026, 11, 2))], at = ["Car fund": d(2026, 11, 15, 0)], paid = ["Car fund": ["2026-11": 600.0]]
        func carry(_ more: [LedgerEntry]) -> NetCarry.Carry { Facts(pay + more, balances: ["Car fund": 300], balancesAt: at, fundPaid: paid, now: d(2026, 12, 1)).carry }
        #expect(carry([spend(600, "Car fund", d(2026, 11, 14))]).held["Car fund"] == 300)
        // Without one, the balance is part of the $500 the plan puts in, not on top of it.
        #expect(carry([]).held["Car fund"] == 500 && carry([]).money == carry([spend(600, "Car fund", d(2026, 11, 14))]).money)
    }

    @Test func aFundPurchaseComesOffHoweverLongAgo() {
        // $1,779 saved; a $575 flight before any pay was recorded, with none recorded at all, or 13 months back.
        for (bought, pay) in [(d(2026, 10, 23), []), (d(2026, 10, 23), [net(3000, d(2026, 11, 1))]), (d(2025, 11, 23), (1...12).map { net(3000, utc.date(byAdding: .month, value: -$0, to: d(2026, 12, 1))!) })] {
            func held(_ typed: Date?) -> Double? { Facts(pay + [spend(575, "Car fund", bought)], balances: ["Car fund": 1779], balancesAt: typed.map { ["Car fund": $0] } ?? [:], now: d(2026, 12, 14)).carry.held["Car fund"] }
            #expect(held(nil) == 1204 && held(d(2026, 12, 1, 0)) == 1779 && held(d(2025, 1, 1)) == 1204)
        }
    }

    @Test func taxPaidBeyondTheReserveIsGone() {
        // $9,000 in, a $6,000 plan and $500 assigned to taxes. A $2,000 payment takes the $500 and $1,500 more.
        let pay = [net(9000, d(2026, 11, 1))], assigned = [NetAssigned(month: "2026-11", target: "Tax reserve", kind: "tax", amount: 500)]
        func facts(_ reserve: Double, _ more: [LedgerEntry] = [], now: Date = d(2026, 12, 3)) -> Facts {
            Facts(pay + more, assigned: assigned, balances: ["Tax reserve": 500], taxPaid: [(date: d(2026, 11, 20), amount: 2000, fromReserve: reserve)], now: now)
        }
        #expect(facts(500).carry.money == 1500 && facts(500).carry.held["Tax reserve"] == 0)
        #expect(facts(500).forecast[0].stillNeeded == 4500)
        #expect(facts(500, now: d(2026, 11, 25)).forecast[1].covered == 1500)                                      // the same within the month
        #expect(facts(500, [spend(2000, "Tax reserve", d(2026, 11, 21))]).carry.money == 1500)                     // imported too: once
        #expect(facts(0).carry.money == 3000)                                                                     // not from the reserve: perhaps the business paid
    }

    @Test func aFundPaysOutOnlyWhatWasPutIn() {
        // $500 a month goes in from the plan; $6,000 arrives every month from July. In November a $2,000 repair: four months' worth.
        let pay = (7...11).map { net(6000, d(2026, $0, 2)) }
        #expect(Facts(pay, now: d(2026, 11, 3)).carry.held["Car fund"] == 2000)
        let repaired = Facts(pay + [spend(2300, "Car fund", d(2026, 11, 20))], now: d(2026, 12, 1))
        #expect(repaired.carry.held["Car fund"] == 200 && repaired.carry.money == 0)
        // Twice, it's empty the second time. Last month's leftover moved in helps once.
        let twice = Facts(pay + [net(9000, d(2026, 11, 3)), spend(2500, "Car fund", d(2026, 11, 10)), spend(2500, "Car fund", d(2026, 11, 20))], now: d(2026, 12, 1))
        #expect(twice.carry.money == 6500 && twice.carry.held["Car fund"] == 0)
        let topped = Facts(pay + [net(9000, d(2026, 11, 3)), spend(5000, "Car fund", d(2026, 11, 20))], moved: [NetAssigned(month: "2026-11", target: "Car fund", kind: "rollover", amount: 1000)], now: d(2026, 12, 1))
        #expect(topped.carry.money == 7500)
        // The balance on screen already includes what was assigned, so that isn't added again.
        let assigned = [NetAssigned(month: "2026-11", target: "Car fund", kind: "fund", amount: 1000)]
        #expect(Facts([net(6000, d(2026, 11, 2))], assigned: assigned, balances: ["Car fund": 1500], now: d(2026, 11, 20)).carry.held["Car fund"] == 500)
    }

    @Test func moneySpentOverThePlanIsNotHereForIt() {
        // $6,000 in for a $6,000 plan. The mortgage came to $4,200, $1,200 more than its line.
        let now = d(2026, 12, 22), pay = net(6000, d(2026, 12, 2)), bill = spend(4200, "Mortgage", d(2026, 12, 3))
        let facts = Facts([pay, bill], now: now)
        #expect(facts.forecast[0].stillNeeded == 1200 && facts.forecast[0].cumulative == -1200 && facts.coverage.needed == 1200)
        #expect(facts.safe.flexibleHere == 800 && facts.safe.awaitingPay == 0 && facts.safe.beyondPlan == 1200)
        #expect(facts.afford(900, now, now: now).level == .notYet && facts.afford(300, now, now: now).level != .notYet)
        // From a surplus it takes nothing from the plan.
        #expect(Facts([pay, net(1200, d(2026, 12, 4)), bill], now: now).safe.flexibleHere == 2000)
        // Net assigned to everyday spending comes before the funds still to fill, but it can't be more than the $1,800 that's in the account.
        func assigned(_ amounts: (Double, Double), _ more: [LedgerEntry] = []) -> Double {
            Facts([pay, bill] + more, assigned: [NetAssigned(month: "2026-12", target: "Mortgage", kind: "bill", amount: amounts.0), NetAssigned(month: "2026-12", target: NetAllocator.flexibleName, kind: "flexible", amount: amounts.1)], now: now).safe.flexibleHere
        }
        #expect(assigned((3000, 2000)) == 1800 && assigned((0, 2000)) == 1800 && assigned((4000, 2000)) == 1800 && assigned((3000, 2000), [net(1200, d(2026, 12, 4))]) == 2000)
        // It says why: every dollar of pay is in, and $1,200 of it went to the bill. Pay still to come is told apart from that.
        #expect(facts.safe.reason("December’s plan") == "\(1200.money) has gone past December’s plan")
        #expect(facts.coverage.detail(now: now, calendar: utc) == "The rest of December needs \(1200.money) more. \(1200.money) has gone past its plan.")
        let late = d(2026, 12, 30), end = Facts([pay, bill], now: late).coverage
        #expect(end.headline(now: late, calendar: utc) == "\(1200.money) has gone past December’s plan." && end.detail(now: late, calendar: utc) == "\(1200.money) more to cover the month.")
        let no = facts.afford(900, now, now: now); #expect(!(no.headline + no.details.joined()).contains("arrived") && !no.details.joined().contains("waiting for pay"))
        let part = Facts([net(5000, d(2026, 12, 2)), bill], now: now)
        #expect(part.safe.awaitingPay == 1000 && part.safe.beyondPlan == 1200 && part.safe.reason("December’s plan") == "\(1000.money) of December’s plan is still waiting for pay and \(1200.money) has gone past it")
        // With that $1,000 in, $800 would be here, as above.
        #expect(part.afford(700, now, now: now).headline == "Not yet. The pay for it hasn’t arrived." && part.afford(900, now, now: now).headline == "Not this month. That money has gone elsewhere.")
        // Extra moved to savings isn't pay that's still to come either.
        let saver = Facts([pay], assigned: [NetAssigned(month: "2026-12", target: "Peace", kind: "extra", amount: 2000)], now: now).safe
        #expect(saver.awaitingPay == 0 && saver.beyondPlan == 2000)
        // January's mortgage paid in December has left the account too, and January needs that much less.
        let ahead = Facts([pay, spend(3000, "Mortgage", d(2026, 12, 3)), spend(3000, "Mortgage", d(2026, 12, 30))], now: d(2026, 12, 30))
        #expect(ahead.safe.flexibleHere == 0 && ahead.forecast[0].stillNeeded == 3000 && ahead.forecast[1].cumulative == -6000)
        #expect(Facts([pay, spend(3000, "Mortgage", d(2026, 12, 3)), spend(3000, "Mortgage", d(2026, 12, 30))], now: d(2027, 1, 1)).forecast[0].stillNeeded == 3000)
    }

    @Test func moneySavedBeyondThePlanIsNotHereForIt() {
        // $6,000 in for a $6,000 plan, then $2,000 of it sent to savings by hand.
        let now = d(2026, 12, 22), facts = Facts([net(6000, d(2026, 12, 2))], assigned: [NetAssigned(month: "2026-12", target: "Peace", kind: "extra", amount: 2000)], now: now)
        #expect(facts.forecast[0].stillNeeded == 2000 && facts.forecast[0].cumulative == -2000)
        #expect(facts.safe.flexibleHere == 0 && facts.safe.beyondPlan == 2000 && facts.safe.awaitingPay == 0)
        // From a surplus it takes nothing from the plan.
        let extra = Facts([net(8000, d(2026, 12, 2))], assigned: [NetAssigned(month: "2026-12", target: "Peace", kind: "extra", amount: 2000)], now: now)
        #expect(extra.forecast[0].stillNeeded == 0 && extra.forecast[0].cumulative == 0 && extra.safe.flexibleHere == 2000)
    }

    @Test func payStillToComeDoesNotMoveAPrepaidBillToTheWrongMonth() {
        // January's mortgage paid December 28; the only Net recorded is dated January 15.
        let facts = Facts([net(5000, d(2027, 1, 15)), spend(3000, "Mortgage", d(2026, 12, 28))], now: d(2026, 12, 29))
        #expect(facts.carry.paidAhead.isEmpty && facts.forecast[0].planned == 6000)
    }

    @Test func thousandsOfEntriesStayQuick() {
        var entries: [LedgerEntry] = []
        for back in 0..<800 { let day = utc.date(byAdding: .day, value: -back, to: d(2026, 12, 20))!; if back % 10 == 0 { entries.append(net(2000, day)) }; for n in 0..<25 { entries.append(spend(Double(n), ["Food", "Fun", "Mortgage", "Car fund"][n % 4], day)) } }
        let start = Date(); _ = NetCarry.carry(nets: entries.filter(\.isNet).map { ($0.date, $0.amount) }, entries: entries, lines: plan, assigned: [], taxLineName: "Tax reserve", now: d(2026, 12, 20), calendar: utc)
        let took = Date().timeIntervalSince(start); print("carry over \(entries.count) entries: \(took)s")
        #expect(took < 2)
    }

    // Judgment call 1 of the December 29 audit, by example.
    @Test func lateNetAlreadySpentDoesNotFundTheNextMonth() {
        let pay = net(4000, d(2026, 11, 28))
        #expect(Facts([pay], now: d(2026, 12, 2)).carry.money == 4000)
        #expect(Facts([pay, spend(1500, "Food", d(2026, 11, 29))], now: d(2026, 12, 2)).carry.money == 2500)
        // Spent before it arrived: something else paid for that.
        #expect(Facts([pay, spend(1500, "Food", d(2026, 11, 20))], now: d(2026, 12, 2)).carry.money == 4000)
        // Earlier pay covers the spending first.
        #expect(Facts([pay, net(6000, d(2026, 11, 2)), spend(1500, "Food", d(2026, 11, 29))], now: d(2026, 12, 2)).carry.money == 4000)
        // Sent to a fund, then partly spent; and assigned to a bill that was then paid, which counts once.
        #expect(Facts([pay, spend(500, "Food", d(2026, 11, 29))], assigned: [NetAssigned(month: "2026-11", target: "Peace", kind: "extra", amount: 1000)], now: d(2026, 12, 2)).carry.money == 2500)
        #expect(Facts([pay, spend(3000, "Mortgage", d(2026, 11, 29))], assigned: [NetAssigned(month: "2026-11", target: "Mortgage", kind: "bill", amount: 3000)], now: d(2026, 12, 2)).carry.money == 1000)
    }

    @Test func aBigMonthCarriesTheMonthsAfterIt() {
        // $20,000 on October 5 against $6,000 a month: October to December, and $2,000 of January.
        let pay = [net(20_000, d(2026, 10, 5))]
        let october = Facts(pay, now: d(2026, 10, 31)), november = Facts(pay, now: d(2026, 11, 1))
        #expect(october.forecast.prefix(4).map(\.stillNeeded) == [0, 0, 0, 4000])
        #expect(november.carry.money == 14_000)
        #expect(november.forecast.prefix(3).map(\.stillNeeded) == [0, 0, 4000])
        // Moved to savings in October, it's gone from November too.
        let saved = Facts(pay, assigned: [NetAssigned(month: "2026-10", target: "Peace", kind: "extra", amount: 14_000)], now: d(2026, 10, 31))
        #expect(saved.forecast[0].gap == 14_000 && saved.forecast[1].stillNeeded == 6000)
        #expect(Facts(pay, assigned: [NetAssigned(month: "2026-10", target: "Peace", kind: "extra", amount: 14_000)], now: d(2026, 11, 1)).carry.money == 0)
    }

    @Test func aBillPaidAheadCountsOnceWhicheverMonthItIs() {
        // Always paid on the 30th for the 3rd. $6,000 a month arrives on the 10th and everything planned is spent.
        var entries: [LedgerEntry] = [spend(3000, "Mortgage", d(2026, 9, 30))]
        for month in 10...12 { entries += [net(6000, d(2026, month, 10)), spend(1500, "Food", d(2026, month, 12)), spend(500, "Fun", d(2026, month, 12)), spend(3000, "Mortgage", d(2026, month, 30))] }
        for (now, next) in [(d(2026, 11, 30, 20), d(2026, 12, 1)), (d(2026, 12, 31), d(2027, 1, 1))] {
            let before = Facts(entries.filter { $0.date <= now }, now: now), after = Facts(entries.filter { $0.date <= next }, now: next)
            #expect(after.carry.paidAhead == ["Mortgage": 3000])
            #expect(after.forecast[0].planned == 3000)
            #expect(before.forecast[1].stillNeeded == 3000 && after.forecast[0].stillNeeded == 3000)
            #expect(after.carry.money == 0)
        }
    }

    @Test func safeToSpendIsLimitedByPayThatHasArrived() {
        // $6,000 planned, $2,000 of it flexible, 10 days left.
        let now = d(2026, 12, 22)
        #expect(Facts([net(6000, d(2026, 12, 2))], now: now).safe.safeToday == 200)
        let short = Facts([net(4900, d(2026, 12, 2))], now: now).safe      // $1,100 to come: $900 of the flexible money is here
        #expect(short.awaitingPay == 1100 && short.flexibleHere == 900 && short.flexibleLeft == 2000 && short.safeToday == 200)
        let little = Facts([net(4050, d(2026, 12, 2))], now: now).safe
        #expect(little.flexibleHere == 50 && little.safeToday == 50 && little.isHeldBack)
        #expect(little.dailyAllowance == 50)      // not the $200 on paper
        // Nothing recorded to go by: the plan alone, as before.
        #expect(SafeToSpend.compute(entries: [], lines: plan, now: now, calendar: utc).safeToday == 200)
        // Assigned to everyday spending by hand, it's there whatever else is waiting.
        #expect(Facts([net(2000, d(2026, 12, 2))], assigned: [NetAssigned(month: "2026-12", target: NetAllocator.flexibleName, kind: "flexible", amount: 1500)], now: now).safe.flexibleHere == 1500)
        // What last month's plan really left can pay for the first days of this one; spent, it can't.
        let november = [net(6000, d(2026, 11, 2)), spend(3000, "Mortgage", d(2026, 11, 3))]
        #expect(Facts(november + [spend(1000, "Food", d(2026, 11, 9))], now: d(2026, 12, 1)).carry.unspent == 1000)      // of $2,000 flexible
        // Only pay is recorded, no spending: the bills in the plan were most likely paid, so only flexible money might be left.
        #expect(Facts([net(6000, d(2026, 11, 2))], now: d(2026, 12, 1)).carry.unspent == 2000)
        #expect(Facts(november + [spend(3000, "Food", d(2026, 11, 9))], now: d(2026, 12, 1)).safe.safeToday == 0)
    }

    @Test func theVerdictQuotesOnlyMoneyThatIsHere() {
        // $900 of $2,000 flexible is here, 10 days left. $3,000 is $1,000 past the budget, and $1,100 of it hasn't arrived.
        let now = d(2026, 12, 22), facts = Facts([net(4900, d(2026, 12, 2))], now: now)
        let small = facts.afford(500, now, now: now), big = facts.afford(3000, now, now: now)
        #expect(small.level == .tight && small.newDailyAllowance == 40)
        #expect(small.details.first?.contains(400.money) == true)
        #expect(big.level == .notYet && big.details.first?.contains(1000.money) == true && big.details[1].contains(1100.money))
    }

    @Test func noBudgetIsNotCalledCovered() {
        let months = CashFlowForecast.months(entries: [net(4900, d(2026, 12, 2))], booked: [], plannedMonthly: 0, now: d(2026, 12, 22), calendar: utc)
        let coverage = PlanCoverage.compute(months: months, lines: [], taxLineName: "", now: d(2026, 12, 22), calendar: utc)
        #expect(coverage.through == nil && coverage.headline(now: d(2026, 12, 22), calendar: utc) == "Add a budget to see how far your pay goes.")
    }

    @Test func theWidgetKeepsTheLimitAsDaysPassAndReadsOldSnapshots() throws {
        let now = d(2026, 12, 22), funding = FlexibleFunding.of(flexible: 2000, planned: 6000, inHand: 4050, unspent: 0, assigned: 0)
        let snapshot = WidgetSnapshot(entries: [], lines: plan, funding: funding, now: now, calendar: utc)
        #expect(snapshot.safeToSpend(at: now, calendar: utc)?.safeToday == 50)
        #expect(snapshot.safeToSpend(at: d(2026, 12, 28), calendar: utc)?.safeToday == 50)
        #expect(try JSONDecoder().decode(WidgetSnapshot.self, from: JSONEncoder().encode(snapshot)) == snapshot)
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as! [String: Any]; old["funding"] = nil
        #expect(try JSONDecoder().decode(WidgetSnapshot.self, from: JSONSerialization.data(withJSONObject: old)).safeToSpend(at: now, calendar: utc)?.safeToday == 200)
    }

    @Test func theChangeSinceYesterdayExplainsPayArriving() {
        let yesterday = d(2026, 12, 21), now = d(2026, 12, 22)
        let waiting = FlexibleFunding.of(flexible: 2000, planned: 6000, inHand: 4000, unspent: 0, assigned: 0), paid = FlexibleFunding.of(flexible: 2000, planned: 6000, inHand: 6000, unspent: 0, assigned: 0)
        let past = WidgetSnapshot(entries: [], lines: plan, funding: waiting, now: yesterday, calendar: utc)
        let change = SpendingChange.explain(entries: [spend(30, "Food", now)], lines: plan, funding: paid, previous: past, now: now, calendar: utc)
        #expect(change.yesterday == 0 && change.today == 170)
        #expect(change.steps.map(\.amount) == [200, -30])
        #expect(change.steps.reduce(0) { $0 + $1.amount } == change.today - change.yesterday)
    }

    @Test func aPaycheckFromTheBufferIsReceivedMoneyCountedOnce() {
        func month(_ received: Double) -> ForecastMonth { CashFlowForecast.months(entries: [net(received, d(2026, 12, 2))], booked: [], plannedMonthly: 6000, now: d(2026, 12, 22), count: 1, paycheck: 5000, calendar: utc)[0] }
        #expect(month(1000).stillNeeded == 1000)      // the paycheck, not paycheck and Net
        #expect(month(5500).stillNeeded == 500)
    }

    @Test func coverageSaysHowFarMoneyGoesDayByDay() {
        func coverage(_ received: Double, now: Date = d(2026, 12, 10)) -> PlanCoverage { Facts([net(received, d(2026, 12, 2))], now: now).coverage }
        // January: $3,000 is due on the 3rd and about $64.52 a day goes to flexible lines.
        #expect(coverage(6000).through == d(2026, 12, 31, 0) && coverage(6000).needed == 6000 && coverage(6000).covered == 0)
        #expect(coverage(6100).through == d(2027, 1, 1, 0))
        #expect(coverage(9200).through == d(2027, 1, 3, 0) && coverage(9200).needed == 2800)
        #expect(coverage(4500).through == d(2026, 12, 23, 0))                 // 3,000 + 23 days
        #expect(coverage(4500, now: d(2026, 12, 28)).through == nil)          // it doesn't reach today
        #expect(coverage(36_000).through == d(2027, 5, 31, 0) && coverage(36_000).nextMonth == nil)
        func words(_ received: Double, now: Date = d(2026, 12, 10)) -> [String] {
            let it = coverage(received, now: now); return [it.headline(now: now, calendar: utc), it.detail(now: now, calendar: utc) ?? ""]
        }
        let january = d(2027, 1, 5).formatted(.dateTime.month(.wide).year())
        #expect(words(6000) == ["What you’ve received covers your plan through December.", "\(january) needs \(6000.money)."])
        #expect(words(9200)[1] == "The rest of \(january) needs \(2800.money) more.")
        #expect(words(4500, now: d(2026, 12, 28)) == ["You’ve received \(4500.money) of the \(6000.money) December needs.", "\(1500.money) more to cover the month."])
        // Calm, whatever the numbers.
        for received in stride(from: 100.0, through: 40_000, by: 700) { for text in words(received) { for word in ["short", "fail", "over budget", "warning"] { #expect(!text.lowercased().contains(word)) } } }
    }

    @Test func thePlanIsOnlyLighterForTaxSetAsideFromGrossThatArrived() {
        let pay = [net(5500, d(2026, 12, 2))]
        #expect(Facts(pay, now: d(2026, 12, 10)).forecast[0].stillNeeded == 500)
        #expect(Facts(pay, setAside: ["2026-12": 2000], now: d(2026, 12, 10)).forecast[0].stillNeeded == 0)
        #expect(Facts(pay, booked: [job(4000, d(2026, 12, 20))], rate: 0.3, now: d(2026, 12, 10)).forecast[0].stillNeeded == 500)
    }
}
