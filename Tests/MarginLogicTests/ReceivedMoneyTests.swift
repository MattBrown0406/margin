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
    init(_ entries: [LedgerEntry], booked: [BookedJobInfo] = [], assigned: [NetAssigned] = [], setAside: [String: Double] = [:], rate: Double = 0, now: Date, count: Int = 6) {
        let key = utc.monthKey(for: now), end = utc.endOfDay(for: now), start = utc.startOfMonth(for: now)
        carry = NetCarry.carry(nets: entries.filter(\.isNet).map { ($0.date, $0.amount) }, entries: entries, lines: plan, assigned: assigned, taxLineName: "Tax reserve", setAside: setAside, now: now, calendar: utc)
        let mine = assigned.filter { $0.month == key }, cover = min(500, setAside[key] ?? 0)
        let spokenFor = Affordability.spokenFor(entries: entries, lines: plan, assigned: mine.map { ($0.target, $0.kind, $0.amount) }, taxLineName: "Tax reserve", taxFromGross: cover, paidAhead: carry.paidAhead, now: now, calendar: utc)
        forecast = CashFlowForecast.months(entries: entries, booked: booked, plannedMonthly: planned, now: now, count: count, carriedIn: carry.money, paidAhead: carry.paidAheadTotal,
                                           taxLine: 500, setAsideByMonth: setAside, setAsideRate: rate, spokenFor: spokenFor, calendar: utc)
        let received = entries.filter { $0.isNet && $0.date >= start && $0.date < end }.total
        let funding = FlexibleFunding.of(flexible: 2000, planned: planned - cover - carry.paidAheadTotal, inHand: received + carry.money, unspent: carry.unspent,
                                         assigned: mine.filter { $0.kind == "flexible" }.reduce(0) { $0 + $1.amount })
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
        if Int.random(in: 0..<4, using: &dice) == 0 { entries.append(spend(Double(Int.random(in: 5...400, using: &dice)), ["Food", "Fun", "Gone"].randomElement(using: &dice)!, day)) }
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
            var balance = 0.0
            for month in stride(from: -7, through: -1, by: 1).map({ utc.date(byAdding: .month, value: $0, to: start)! }) {
                let mine = entries.filter { utc.isSameMonth($0.date, month) }.sorted { ($0.date, $0.isNet ? 0 : 1) < ($1.date, $1.isNet ? 0 : 1) }
                for entry in mine { balance = entry.isNet ? balance + entry.amount : max(0, balance - entry.amount) }
                balance = max(0, balance - assigned.filter { $0.month == utc.monthKey(for: month) && ["fund", "extra"].contains($0.kind) }.reduce(0) { $0 + $1.amount })
            }
            #expect(facts.carry.money >= 0 && facts.carry.money + facts.carry.unspent <= balance + 0.02)
            // Across the months ahead, what's covered adds up to no more than what's here.
            let covered = facts.forecast.reduce(0) { $0 + $1.covered }
            #expect(covered <= facts.forecast[0].inHand + 0.01)
            #expect(facts.safe.safeToday <= facts.safe.flexibleHere + 0.001)
        }
    }

    @Test func theForecastDoesNotJumpOnTheFirst() {
        // Pay that arrived before the last days of the month: tomorrow's numbers are today's, one month on.
        var dice = Dice(state: 23)
        for _ in 0..<300 {
            let last = d(2026, 11, 30, 20), first = d(2026, 12, 1, 8)
            var (entries, assigned) = ledger(&dice, now: last)
            entries.removeAll { $0.isNet && utc.component(.day, from: $0.date) > 24 }
            assigned.removeAll { $0.kind == "bill" || $0.kind == "flexible" }       // promised beyond the plan: checked below, by the balance
            let before = Facts(entries, assigned: assigned, now: last), after = Facts(entries, assigned: assigned, now: first)
            #expect(abs(max(0, before.forecast[1].covered) - after.forecast[0].covered) < 0.02, "\(before.forecast[1].covered) \(after.forecast[0].covered)")
            #expect(abs(before.forecast[2].covered - after.forecast[1].covered) < 0.02)
        }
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
        // $900 of $2,000 flexible is here, 10 days left.
        let now = d(2026, 12, 22), facts = Facts([net(4900, d(2026, 12, 2))], now: now)
        let small = facts.afford(500, now, now: now), big = facts.afford(3000, now, now: now)
        #expect(small.level == .tight && small.newDailyAllowance == 40)
        #expect(small.details.first?.contains(400.money) == true)
        #expect(big.level == .notYet && big.details.first?.contains(2100.money) == true)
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
