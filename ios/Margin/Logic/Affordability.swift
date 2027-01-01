import Foundation

/// The app's own answer to "Can I afford this?", computed from the plan and money that has already arrived. The assistant
/// only explains it.
struct AffordabilityVerdict: Equatable, Codable {
    enum Level: String, Codable { case comfortable, tight, notYet }
    var level: Level
    var headline: String
    var details: [String]
    /// Daily allowance for the rest of the month after buying it (current month only).
    var newDailyAllowance: Double?
    /// The month received money covers it in.
    var fitsInMonth: Date?
    /// Monthly amount to set aside from now, on top of the plan, to have it by the requested month.
    var suggestedMonthlySetAside: Double?
    /// A what-if beside the verdict, never part of it: the month it would fit if everything booked paid on time.
    var fitsIfBookedPays: Date?
}

enum Affordability {
    private static let halfCent = 0.005

    /// This month's money beyond the plan that isn't free: spending over the plan, and Net assigned beyond it (extra sent to a
    /// fund). A repair or a tax payment comes out of the balance saved for it first, and counts only past that.
    struct SpokenFor: Equatable {
        var now = 0.0
        /// The part of it that was saved: moved out of reach on purpose, so it's gone whether or not the plan is covered.
        var saved = 0.0
        /// What's still gone from later months: next month's bill paid now is in next month's plan already.
        var later = 0.0
        /// Next month's bills already paid, by category.
        var paidAhead: [String: Double] = [:]
        /// The spending over the plan in `now`, by line (the everyday lines as one), next month's bills left out.
        var over: [String: Double] = [:]
        /// What everything but everyday spending has had of this month's money: paid, or assigned if that's more. (A fund's own balance pays
        /// first.)
        var elsewhere = 0.0
        /// Spending over the plan that nothing was assigned for: it came out of Net that would otherwise be left to assign.
        var notAssigned = 0.0
        /// Money that has really gone past what the plan allowed for it, so this month's plan can't use it either.
        var overspent: Double { over.values.reduce(0, +) + paidAhead.values.reduce(0, +) }
    }

    /// - Parameters:
    ///   - taxFromGross: how much of the tax line is funded by tax already set aside from received Gross. Net assigned to that
    ///     part of the line is saved, though the plan doesn't need it.
    ///   - held: what funds and the tax reserve held when the month began, by line (`NetCarry.Carry`).
    ///   - counted: how much of what the plan puts in each fund `held` may include already (`NetCarry.Carry`).
    ///   - paidAhead: this month's bills already paid last month (`NetCarry.Carry`): another payment is beyond the plan.
    ///   - next: next month's plan, if it's another one: what a bill paid early is for.
    static func spokenFor(entries: [LedgerEntry], lines: [PlanLine], next: [PlanLine]? = nil, assigned: [(target: String, kind: String, amount: Double)], taxLineName: String, taxFromGross: Double,
                          held: [String: Double] = [:], counted: [String: Double] = [:], paidAhead: [String: Double] = [:], now: Date, calendar: Calendar = .books) -> SpokenFor {
        let tomorrow = calendar.endOfDay(for: now)
        let month = calendar.startOfMonth(for: now), entries = entries.matchingRefunds(calendar: calendar)
        let spending = entries.filter { $0.isPersonalExpense && calendar.isSameMonth($0.date, now) && ($0.amount > 0 || $0.date < tomorrow) && !$0.undoesPurchase(before: month) }
        let spent = Dictionary(spending.map { ($0.category, $0.amount) }, uniquingKeysWith: +), byName = Dictionary(lines.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let nextByName = next.map { Dictionary($0.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a }) } ?? byName
        let everyday = lines.filter(\.isFlexible).reduce(0) { $0 + $1.monthlyLimit }
        var flexible = 0.0, over: [String: Double] = [:], prepaid: [String: Double] = [:]
        let isTax: (String) -> Bool = { $0.caseInsensitiveCompare(taxLineName) == .orderedSame }
        let nextMonth = calendar.date(byAdding: .month, value: 1, to: calendar.startOfMonth(for: now)) ?? now
        // Tax payments from the planner aren't among the entries, but can still take more than the reserve gets this month.
        let short = Dictionary(lines.filter { isTax($0.name) && spent[$0.name] == nil && (held[$0.name] ?? 0) < 0 }.map { ($0.name, 0.0) }, uniquingKeysWith: { a, _ in a })
        for (category, amount) in spent.merging(short, uniquingKeysWith: { a, _ in a }) {
            guard let line = byName[category] else { over[category] = max(0, amount); continue }
            if line.isFund || isTax(category) {
                // What was saved for it before, what the plan (or an assignment, if more) puts in this month, and any extra.
                let given = assigned.filter { isTax(category) ? $0.kind == AllocationTarget.Kind.tax.rawValue : $0.kind == AllocationTarget.Kind.fund.rawValue && $0.target == category }.reduce(0) { $0 + $1.amount }
                let more = assigned.filter { $0.kind == AllocationTarget.Kind.extra.rawValue && $0.target == category }.reduce(0) { $0 + $1.amount }
                let fromPlan = line.monthlyLimit - (isTax(category) ? min(line.monthlyLimit, max(0, taxFromGross)) : 0)
                let put = given + max(0, fromPlan - given - (counted[category] ?? 0))
                over[category] = max(0, amount - (held[category] ?? 0) - put - more)
            } else if line.isFlexible { flexible += amount }
            else {
                let beyond = max(0, amount - max(0, line.monthlyLimit - (paidAhead[category] ?? 0)))
                over[category] = beyond
                if let bill = nextByName[category], !bill.isFlexible, !bill.isFund {
                    // By the bill as it is next month or as it was when it was paid: a new amount or due day doesn't make it unpaid.
                    let paid = [bill, line].compactMap { bill in bill.dueDay.map { BillPayments.early(category, dueDay: $0, planned: bill.monthlyLimit, in: nextMonth, entries: entries, now: now, calendar: calendar) } }.max() ?? 0
                    let early = min(beyond, bill.monthlyLimit, paid)
                    if early > halfCent { prepaid[category] = early; over[category] = beyond - early }
                }
            }
        }
        let beyondPlan = savedBeyondPlan(assigned: assigned, lines: lines, taxLineName: taxLineName, taxFromGross: taxFromGross)
        over[NetAllocator.flexibleName] = max(0, flexible - everyday)
        // Net promised to a line past its plan, and past what it has spent, isn't free for anything else.
        let saves: Set<String> = [AllocationTarget.Kind.fund.rawValue, AllocationTarget.Kind.tax.rawValue, AllocationTarget.Kind.extra.rawValue]
        let promised = Dictionary(assigned.filter { !saves.contains($0.kind) }.map { ($0.target, $0.amount) }, uniquingKeysWith: +).reduce(0.0) { sum, line in
            let isEveryday = line.key == NetAllocator.flexibleName
            return sum + max(0, line.value - max(isEveryday ? everyday : max(0, (byName[line.key]?.monthlyLimit ?? 0) - (paidAhead[line.key] ?? 0)), isEveryday ? flexible : spent[line.key] ?? 0))
        }
        let flexibleNames = Set(lines.filter(\.isFlexible).map(\.name)), pots = Set(lines.filter { $0.isFund || isTax($0.name) }.map(\.name))
        /// Put in a fund that's a bill or an everyday line now: a goal of its name has it.
        func inGoal(_ one: (target: String, kind: String, amount: Double)) -> Bool { saves.contains(one.kind) && byName[one.target] != nil && !pots.contains(one.target) }
        let given = Dictionary(assigned.filter { $0.kind != AllocationTarget.Kind.flexible.rawValue && !inGoal($0) }.map { ($0.target, $0.amount) }, uniquingKeysWith: +)
        let inGoals: Double = assigned.filter(inGoal).reduce(0.0) { $0 + $1.amount }
        let elsewhere: Double = Set(given.keys).union(spent.keys).union(short.keys).subtracting(flexibleNames).reduce(inGoals) { sum, name in
            let inPot: Double = pots.contains(name) ? held[name] ?? 0 : 0
            return sum + max(0, (spent[name] ?? 0) - inPot, given[name] ?? 0)
        }
        /// Assigned to a line past what the plan has for it, which pays for spending over the plan. (What a pot was given is taken off its already.)
        let covered = Dictionary(assigned.filter { !saves.contains($0.kind) }.map { ($0.target, $0.amount) }, uniquingKeysWith: +).reduce(into: [String: Double]()) { sums, line in
            let planned = line.key == NetAllocator.flexibleName ? everyday : pots.contains(line.key) ? 0 : max(0, (byName[line.key]?.monthlyLimit ?? 0) - (paidAhead[line.key] ?? 0))
            sums[line.key] = max(0, line.value - planned)
        }
        let notAssigned = over.merging(prepaid, uniquingKeysWith: +).reduce(0) { $0 + max(0, $1.value - (covered[$1.key] ?? 0)) }
        let total = over.values.reduce(0, +) + prepaid.values.reduce(0, +) + promised + beyondPlan
        return SpokenFor(now: (total * 100).rounded() / 100, saved: (beyondPlan * 100).rounded() / 100, later: ((total - prepaid.values.reduce(0, +)) * 100).rounded() / 100, paidAhead: prepaid, over: over.filter { $0.value > halfCent }, elsewhere: elsewhere,
                         notAssigned: (notAssigned * 100).rounded() / 100)
    }

    /// Net assigned past what the plan needs: extra sent to a fund or goal, or a fund given more than its line.
    static func savedBeyondPlan(assigned: [(target: String, kind: String, amount: Double)], lines: [PlanLine], taxLineName: String, taxFromGross: Double) -> Double {
        let byName = Dictionary(lines.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let isTax: (String) -> Bool = { $0.caseInsensitiveCompare(taxLineName) == .orderedSame }
        let extra = AllocationTarget.Kind.extra.rawValue, saved = [AllocationTarget.Kind.fund.rawValue, AllocationTarget.Kind.tax.rawValue]
        let savedByLine = Dictionary(assigned.filter { saved.contains($0.kind) }.map { ($0.target, $0.amount) }, uniquingKeysWith: +)
        return assigned.filter { $0.kind == extra }.reduce(0) { $0 + $1.amount } + savedByLine.reduce(0) { sum, line in
            // (A fund made a bill or an everyday line, whose money a goal of its name keeps: the plan got nothing of it.)
            let planned = byName[line.key].map { $0.isFund || isTax($0.name) ? $0.monthlyLimit : 0 } ?? 0
            return sum + max(0, line.value - (planned - (isTax(line.key) ? min(planned, max(0, taxFromGross)) : 0)))
        }
    }

    /// Only received money decides the level. Booked work is mentioned after it, as what would happen if it paid.
    /// - Parameters:
    ///   - safe, forecast: built with this month's `FlexibleFunding` and `spokenFor`.
    ///   - tracksPay: false for someone who has never recorded Net, who has only the plan to go by.
    static func evaluate(amount: Double, in month: Date, now: Date, safe: SafeToSpend, forecast: [ForecastMonth], tracksPay: Bool = true, calendar: Calendar = .books) -> AffordabilityVerdict {
        let name: (Date) -> String = { calendar.text($0, .dateTime.month(.wide)) }
        let monthsAway = calendar.monthsBetween(now, month), currentStart = calendar.startOfMonth(for: now)
        let target = forecast.first { calendar.isSameMonth($0.monthStart, month) }
        let ifBooked = ifBookedPays(amount: amount, from: max(currentStart, calendar.startOfMonth(for: month)), now: currentStart, safe: safe, forecast: forecast, calendar: calendar)

        if monthsAway <= 0 {
            // Sums of cents carry tiny floating-point error, so under half a cent is nothing.
            let missing = safe.planLacks, here = safe.flexibleHere, planOnly = "No Net transfers are recorded, so this goes by your plan alone."
            if amount <= safe.flexibleLeft + halfCent {
                guard amount <= here + halfCent else {
                    // Pay still to come only helps as far as nothing else went past the plan.
                    let payWouldDo = safe.awaitingPay > halfCent && amount <= safe.flexibleLeft - safe.beyondPlan + halfCent
                    return AffordabilityVerdict(level: .notYet, headline: payWouldDo ? "Not yet. The pay for it hasn’t arrived." : "Not this month. That money has gone elsewhere.",
                                                details: ["It fits your flexible budget, but \(safe.reason("\(name(now))’s plan")).",
                                                          here > halfCent ? "Received money covers \(here.money) of flexible spending so far." : "Received money goes to the rest of the plan first."] + ifBooked.note,
                                                newDailyAllowance: nil, fitsInMonth: nil, suggestedMonthlySetAside: nil, fitsIfBookedPays: ifBooked.month)
                }
                let left = max(0, here - amount), daily = left / Double(max(1, safe.daysLeft))
                let comfortable = amount <= here * 0.5 && missing == 0 && tracksPay
                let notes = !tracksPay ? [planOnly]
                    : missing > 0 ? ["\(safe.reason("\(name(now))’s plan")). This stays within what’s here."] : []
                return AffordabilityVerdict(level: comfortable ? .comfortable : .tight,
                                            headline: !tracksPay ? "It fits your plan." : comfortable ? "Yes, it fits in this month’s flexible money." : "Yes, but it makes the rest of the month tight.",
                                            details: ["Leaves \(left.money) flexible for the next \(safe.daysLeft) days, about \(daily.money) a day."] + notes,
                                            newDailyAllowance: daily, fitsInMonth: nil, suggestedMonthlySetAside: nil)
            }
            let shortfall = amount - here, over = "It’s \((amount - safe.flexibleLeft).money) more than your flexible budget has left."
            // What's left of the budget may not all be here yet.
            let waiting = !tracksPay ? [planOnly] : safe.isHeldBack ? ["Also, \(safe.reason("\(name(now))’s plan"))."] : []
            // Received beyond this month's plan, as far as the later months it already covers don't need it.
            let beyondPlan = target.map { headroom(at: $0, in: forecast) } ?? 0
            if beyondPlan >= shortfall - halfCent {
                let next = CashFlowForecast.firstUncovered(forecast).map { ["It would otherwise go toward \(name($0.monthStart))’s plan."] } ?? []
                return AffordabilityVerdict(level: .tight, headline: "Only if you use income beyond this month’s plan.",
                                            details: [over, "You’ve received \(beyondPlan.money) that this month’s plan doesn’t need."] + next,
                                            newDailyAllowance: 0, fitsInMonth: nil, suggestedMonthlySetAside: nil)
            }
            return AffordabilityVerdict(level: .notYet, headline: "Not this month.", details: [over] + waiting + ifBooked.note,
                                        newDailyAllowance: nil, fitsInMonth: nil, suggestedMonthlySetAside: nil, fitsIfBookedPays: ifBooked.month)
        }

        if !tracksPay {
            return AffordabilityVerdict(level: .notYet, headline: "Stabilis can’t tell yet.", details: ["No Net transfers are recorded, so there’s no received money to go by. Record one when pay reaches your personal account."] + ifBooked.note,
                                        newDailyAllowance: nil, fitsInMonth: nil, suggestedMonthlySetAside: amount / Double(monthsAway + 1), fitsIfBookedPays: ifBooked.month)
        }
        let running = target.map { headroom(at: $0, in: forecast) } ?? 0
        if running >= amount - halfCent {
            return AffordabilityVerdict(level: running >= amount * 1.5 ? .comfortable : .tight, headline: "Yes, from money you’ve already received.",
                                        details: ["It covers your plan through \(name(month)) with \(running.money) to spare."],
                                        newDailyAllowance: nil, fitsInMonth: target?.monthStart, suggestedMonthlySetAside: nil)
        }
        // The plan's own needs are met from pay as it comes, so only the purchase is spread over the months until then.
        let setAside = (amount - max(0, running)) / Double(monthsAway + 1)
        let needed = forecast.filter { $0.monthStart <= (target?.monthStart ?? .distantFuture) }.reduce(0) { $0 + $1.stillNeeded }
        let position = needed > halfCent ? "Your plan needs \(needed.money) more pay to be covered through \(name(month)), before this."
            : "Your plan is covered through \(name(month)) with \(max(0, running).money) to spare."
        return AffordabilityVerdict(level: .notYet, headline: "Not from what you’ve received so far.",
                                    details: [position, "Setting aside \(setAside.money) a month as pay arrives, on top of your plan, would cover it."] + ifBooked.note,
                                    newDailyAllowance: nil, fitsInMonth: nil, suggestedMonthlySetAside: setAside, fitsIfBookedPays: ifBooked.month)
    }

    /// What can be spent in `month` without leaving it or a later month short. A purchase lowers the running total
    /// of its month and every month after it, so this is the lowest of those totals — up to the first later month
    /// that is already short without it (that shortfall is separate).
    static func headroom(at month: ForecastMonth, in forecast: [ForecastMonth], of total: (ForecastMonth) -> Double = \.cumulative) -> Double {
        var running = total(month)
        for later in forecast where later.monthStart > month.monthStart {
            if total(later) < -halfCent { break }
            running = min(running, total(later))
        }
        return running
    }

    /// The first month from `start` the purchase would fit in if booked work paid on time, and a line saying so.
    private static func ifBookedPays(amount: Double, from start: Date, now currentStart: Date, safe: SafeToSpend, forecast: [ForecastMonth], calendar: Calendar) -> (month: Date?, note: [String]) {
        guard CashFlowForecast.booked(forecast) > halfCent else { return (nil, []) }
        let fits = forecast.first { month in
            guard month.monthStart >= start else { return false }
            let beyond = headroom(at: month, in: forecast, of: \.cumulativeIfPaid)
            // This month the flexible budget can pay for it too, once the plan is funded.
            return beyond >= amount - halfCent || (month.monthStart == currentStart && safe.flexibleLeft + beyond >= amount - halfCent)
        }
        let through = forecast.filter { $0.monthStart <= (fits?.monthStart ?? .distantFuture) }, booked = CashFlowForecast.booked(through)
        guard let fits, booked > halfCent else { return (nil, ["Booked, not received yet: \(CashFlowForecast.booked(forecast).money). It isn’t counted here."]) }
        return (fits.monthStart, ["Booked, not received yet: \(booked.money). If it all pays on time, this would fit in \(calendar.text(fits.monthStart, .dateTime.month(.wide)))."])
    }
}
