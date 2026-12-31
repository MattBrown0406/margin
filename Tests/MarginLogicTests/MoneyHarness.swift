import Foundation
import Testing
@testable import MarginLogic

/// What `MoneyFacts` works out together, for any plan.

let rc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
func rD(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date { rc.date(from: DateComponents(year: y, month: m, day: d, hour: h))! }
func rN(_ a: Double, _ d: Date) -> LedgerEntry { LedgerEntry(date: d, amount: a, category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net") }
func rG(_ a: Double, _ d: Date, job: UUID = UUID()) -> LedgerEntry { LedgerEntry(date: d, amount: a, category: "Revenue", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: job) }
func rS(_ a: Double, _ c: String, _ d: Date) -> LedgerEntry { LedgerEntry(date: d, amount: a, category: c, isIncome: false, ledgerScope: "personal") }

struct PlanFacts {
    var carry: NetCarry.Carry
    var forecast: [ForecastMonth]
    var safe: SafeToSpend
    var coverage: PlanCoverage
    var funding: FlexibleFunding?
    var leftToAssign: Double
    var spokenFor: Affordability.SpokenFor
    var plan: [PlanLine]
    var planned: Double
    var now: Date

    init(plan: [PlanLine], entries: [LedgerEntry], assigned: [NetAssigned] = [], booked: [BookedJobInfo] = [],
         setAside: [String: Double] = [:], taxAdjustment: Double = 0, balances: [String: Double] = [:],
         balancesAt: [String: Date] = [:], fundPaid: [String: [String: Double]] = [:], moved: [NetAssigned] = [],
         taxPaid: [(date: Date, amount: Double, fromReserve: Double)] = [], rolled: [NetAssigned] = [],
         paycheck: Double = 0, taxLineName: String = "Tax reserve", rate: Double = 0, now: Date, count: Int = 6) {
        self.plan = plan; self.now = now
        let key = rc.monthKey(for: now), start = rc.startOfMonth(for: now), end = rc.endOfDay(for: now)
        planned = plan.reduce(0) { $0 + $1.monthlyLimit }
        let taxLine = plan.filter { $0.name.caseInsensitiveCompare(taxLineName) == .orderedSame }.reduce(0) { $0 + $1.monthlyLimit }
        // MoneyTools: the tax pot's "balance" is adjustment + all set-asides + all tax assignments.
        var bal = balances
        if let tax = plan.first(where: { $0.name.caseInsensitiveCompare(taxLineName) == .orderedSame }) {
            bal[tax.name] = taxAdjustment + setAside.values.reduce(0, +) + assigned.filter { $0.kind == "tax" }.reduce(0) { $0 + $1.amount }
        }
        let nets = entries.filter(\.isNet).map { (date: $0.date, amount: $0.amount) }
        carry = NetCarry.carry(nets: nets, entries: entries, lines: plan, assigned: assigned, taxLineName: taxLineName,
                              setAside: setAside, balances: bal, balancesAt: balancesAt, fundPaid: fundPaid,
                              moved: moved + rolled, taxPaid: taxPaid, now: now, calendar: rc)
        let mine = assigned.filter { $0.month == key }
        let fromGross = min(taxLine, setAside[key] ?? 0)
        spokenFor = Affordability.spokenFor(entries: entries + NetCarry.beyondReserve(taxPaid, entries: entries, lines: plan, taxLineName: taxLineName),
                                            lines: plan, assigned: mine.map { ($0.target, $0.kind, $0.amount) }, taxLineName: taxLineName,
                                            taxFromGross: fromGross, held: carry.canPay, counted: carry.counted, paidAhead: carry.paidAhead, now: now, calendar: rc)
        forecast = CashFlowForecast.months(entries: entries, booked: booked, plannedMonthly: planned, now: now, count: count,
                                           carriedIn: carry.money, paycheck: paycheck, paidAhead: carry.paidAheadTotal, taxLine: taxLine,
                                           setAsideByMonth: setAside, setAsideRate: rate, spokenFor: spokenFor, calendar: rc)
        coverage = PlanCoverage.compute(months: Array(forecast.prefix(6)), lines: plan, taxLineName: taxLineName, paidAhead: carry.paidAhead, now: now, calendar: rc)
        let received = entries.filter { $0.isNet && $0.date >= start && $0.date < end }.total
        let flexible = plan.filter(\.isFlexible).reduce(0) { $0 + $1.monthlyLimit }
        let saved = Affordability.savedBeyondPlan(assigned: mine.map { ($0.target, $0.kind, $0.amount) }, lines: plan, taxLineName: taxLineName, taxFromGross: fromGross)
        let prevKey = rc.monthKey(for: rc.date(byAdding: .month, value: -1, to: start)!)
        let unspent = max(0, carry.unspent - rolled.filter { $0.month == prevKey }.reduce(0) { $0 + $1.amount })
        if nets.contains(where: { $0.date < end }) {
            funding = FlexibleFunding.of(flexible: flexible, planned: planned - fromGross - carry.paidAheadTotal,
                                         inHand: max(received + carry.money, paycheck) - saved, overspent: spokenFor.overspent, saved: spokenFor.saved, unspent: FlexibleFunding.unspent(unspent, net: received + carry.money, paycheck: paycheck),
                                         assigned: mine.filter { $0.kind == "flexible" }.reduce(0) { $0 + $1.amount },
                                         elsewhere: spokenFor.elsewhere)
        } else { funding = nil }
        safe = SafeToSpend.compute(entries: entries, lines: plan, funding: funding, now: now, calendar: rc)
        leftToAssign = max(0, received + carry.money - mine.reduce(0) { $0 + $1.amount } - spokenFor.notAssigned)
    }

    func afford(_ amount: Double, _ month: Date) -> AffordabilityVerdict {
        Affordability.evaluate(amount: amount, in: month, now: now, safe: safe, forecast: forecast, tracksPay: funding != nil, calendar: rc)
    }
    /// Total cash the app believes is here at the start of this month: carried money + unspent + everything held.
    var totalCash: Double { carry.money + carry.unspent + carry.held.values.reduce(0, +) }

    func dump(_ label: String) {
        print("=== \(label) @ \(rc.dayKey(for: now)) ===")
        print(String(format: "  carry.money=%.2f unspent=%.2f paidAhead=%@ total=%.2f", carry.money, carry.unspent, "\(carry.paidAhead.mapValues { ($0 * 100).rounded() / 100 })", totalCash))
        print("  held=\(carry.held.mapValues { ($0 * 100).rounded() / 100 }) unmoved=\(carry.unmoved.mapValues { ($0 * 100).rounded() / 100 }) counted=\(carry.counted.mapValues { ($0 * 100).rounded() / 100 })")
        print(String(format: "  over=%@ paidOver=%.2f", "\(carry.over.mapValues { ($0 * 100).rounded() / 100 })", carry.paidOver))
        print(String(format: "  safeToday=%.2f flexLeft=%.2f flexHere=%.2f fundedLeft=%.2f awaiting=%.2f", safe.safeToday, safe.flexibleLeft, safe.flexibleHere, safe.fundedLeft, safe.awaitingPay))
        print(String(format: "  funding.limit=%@ leftToAssign=%.2f spokenFor.now=%.2f saved=%.2f later=%.2f", funding.map { String(format: "%.2f", $0.limit) } ?? "nil", leftToAssign, spokenFor.now, spokenFor.saved, spokenFor.later))
        print("  coverage: \(coverage.through.map { rc.dayKey(for: $0) } ?? "nil") next=\(coverage.nextMonth.map { rc.monthKey(for: $0) } ?? "nil") needed=\(coverage.needed) covered=\(coverage.covered)")
        for m in forecast.prefix(4) {
            print(String(format: "  %@ recv=%.2f carriedIn=%.2f planned=%.2f stillNeeded=%.2f cumulative=%.2f", rc.monthKey(for: m.monthStart), m.receivedNet, m.carriedIn, m.planned, m.stillNeeded, m.cumulative))
        }
    }
}
