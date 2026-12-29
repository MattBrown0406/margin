import Foundation

/// The app's own answer to "Can I afford this?", computed from the plan. The assistant only explains it.
struct AffordabilityVerdict: Equatable, Codable {
    enum Level: String, Codable { case comfortable, tight, notYet }
    var level: Level
    var headline: String
    var details: [String]
    /// Daily allowance for the rest of the month after buying it (current month only).
    var newDailyAllowance: Double?
    /// Earliest forecast month whose running surplus covers the amount.
    var fitsInMonth: Date?
    /// Monthly amount to set aside from now to have it by the requested month.
    var suggestedMonthlySetAside: Double?
}

enum Affordability {
    private static let halfCent = 0.005

    /// This month's money beyond the plan that isn't free, though the forecast (Net against the plan) counts it as
    /// surplus: spending over the plan, and Net assigned beyond it (extra sent to a fund). Funds and the tax line are
    /// left out of the spending, since a repair or a tax payment comes out of the balance saved for it.
    static func spokenFor(entries: [LedgerEntry], lines: [PlanLine], assigned: [(target: String, kind: String, amount: Double)], taxLineName: String,
                          now: Date, calendar: Calendar = .current) -> Double {
        let tomorrow = calendar.endOfDay(for: now)
        let spending = entries.filter { $0.isPersonalExpense && calendar.isSameMonth($0.date, now) && ($0.amount > 0 || $0.date < tomorrow) }
        let spent = Dictionary(spending.map { ($0.category, $0.amount) }, uniquingKeysWith: +), byName = Dictionary(lines.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var flexible = -lines.filter(\.isFlexible).reduce(0) { $0 + $1.monthlyLimit }, over = 0.0
        for (category, amount) in spent {
            guard let line = byName[category] else { over += max(0, amount); continue }
            if line.isFlexible { flexible += amount }
            else if !line.isFund, category.caseInsensitiveCompare(taxLineName) != .orderedSame { over += max(0, amount - line.monthlyLimit) }
        }
        let extra = AllocationTarget.Kind.extra.rawValue, saved = [AllocationTarget.Kind.fund.rawValue, AllocationTarget.Kind.tax.rawValue]
        let savedByLine = Dictionary(assigned.filter { saved.contains($0.kind) }.map { ($0.target, $0.amount) }, uniquingKeysWith: +)
        let beyondPlan = assigned.filter { $0.kind == extra }.reduce(0) { $0 + $1.amount } + savedByLine.reduce(0) { $0 + max(0, $1.value - (byName[$1.key]?.monthlyLimit ?? 0)) }
        return ((max(0, flexible) + over + beyondPlan) * 100).rounded() / 100
    }

    /// - Parameter spokenFor: this month's surplus that's already spent or saved (`spokenFor(entries:…)`).
    static func evaluate(amount: Double, in month: Date, now: Date, safe: SafeToSpend, forecast: [ForecastMonth], spokenFor: Double = 0, calendar: Calendar = .current) -> AffordabilityVerdict {
        let monthName = month.formatted(.dateTime.month(.wide))
        let monthsAway = calendar.monthsBetween(now, month)
        let target = forecast.first { calendar.isSameMonth($0.monthStart, month) }
        let currentStart = calendar.startOfMonth(for: now)
        // Earliest month (after this one) where buying it leaves that month and the ones after it covered.
        let fitsLater = forecast.first { $0.monthStart > currentStart && $0.monthStart >= calendar.startOfMonth(for: month) && headroom(at: $0, in: forecast) - spokenFor >= amount - halfCent }?.monthStart

        if monthsAway <= 0 {
            // Only personal Net funds the plan. Until Net already received covers this month's plan, flexible
            // money on paper isn't money in hand, so never call it comfortable.
            // Sums of cents carry tiny floating-point error, so under half a cent is nothing.
            let missing = (target?.planned ?? 0) - (target?.inHand ?? 0), notYetReceived = missing > halfCent ? missing : 0
            let unfunded = notYetReceived
            let stillShort = max(0, -(target?.gap ?? 0))
            let unfundedNote: [String] = notYetReceived == 0 ? [] : stillShort > 0
                ? ["Your plan is still \(stillShort.money) short of funded this month, even counting booked work."]
                : ["This assumes \(notYetReceived.money) of booked Net arrives this month as expected."]
            if amount <= safe.flexibleLeft + halfCent {
                let left = max(0, safe.flexibleLeft - amount), daily = left / Double(max(1, safe.daysLeft))
                let comfortable = amount <= safe.flexibleLeft * 0.5 && unfunded == 0
                return AffordabilityVerdict(level: comfortable ? .comfortable : .tight,
                                            headline: comfortable ? "Yes, it fits in this month’s flexible money." : "Yes, but it makes the rest of the month tight.",
                                            details: ["Leaves \(left.money) flexible for the next \(safe.daysLeft) days, about \(daily.money) a day."] + unfundedNote,
                                            newDailyAllowance: daily, fitsInMonth: nil, suggestedMonthlySetAside: nil)
            }
            let shortfall = amount - safe.flexibleLeft
            // Unassigned Net is spendable only as far as later months don't need this month's surplus.
            let unassignedReceived = min(max(0, (target?.inHand ?? 0) - (target?.planned ?? 0)), target.map { headroom(at: $0, in: forecast) } ?? 0) - spokenFor
            if unassignedReceived >= shortfall - halfCent {
                return AffordabilityVerdict(level: .tight, headline: "Only if you use income you haven’t assigned yet.",
                                            details: ["It’s \(shortfall.money) more than your flexible money left.", "You have \(unassignedReceived.money) of this month’s Net not assigned to the plan."],
                                            newDailyAllowance: 0, fitsInMonth: nil, suggestedMonthlySetAside: nil)
            }
            return AffordabilityVerdict(level: .notYet, headline: "Not this month.",
                                        details: ["It’s \(shortfall.money) more than your flexible money left."] + (fitsLater.map { ["Booked work covers it by \($0.formatted(.dateTime.month(.wide).year()))."] } ?? []),
                                        newDailyAllowance: nil, fitsInMonth: fitsLater, suggestedMonthlySetAside: nil)
        }

        let running = (target.map { headroom(at: $0, in: forecast) } ?? 0) - spokenFor
        if running >= amount - halfCent {
            return AffordabilityVerdict(level: running >= amount * 1.5 ? .comfortable : .tight,
                                        headline: "Yes, if booked work pays as expected.",
                                        details: ["Booked jobs leave about \(running.money) beyond your plan by \(monthName)."],
                                        newDailyAllowance: nil, fitsInMonth: target?.monthStart, suggestedMonthlySetAside: nil)
        }
        // Cover the purchase and any deficit, spread over the months from now through the purchase month.
        let setAside = (amount - running) / Double(monthsAway + 1)
        let position = running < 0 ? "Booked work leaves your plan \((-running).money) short by \(monthName)." : "Booked work leaves \(running.money) beyond your plan by \(monthName)."
        return AffordabilityVerdict(level: .notYet, headline: "Not on what’s booked so far.",
                                    details: [position, "Setting aside \(setAside.money) a month from now would cover it."],
                                    newDailyAllowance: nil, fitsInMonth: fitsLater, suggestedMonthlySetAside: setAside)
    }

    /// What can be spent in `month` without leaving it or a later month short. A purchase lowers the running total
    /// of its month and every month after it, so this is the lowest of those totals — up to the first later month
    /// that is already short without it (that shortfall is separate).
    static func headroom(at month: ForecastMonth, in forecast: [ForecastMonth]) -> Double {
        var running = month.cumulative
        for later in forecast where later.monthStart > month.monthStart {
            if later.isRunningShort { break }
            running = min(running, later.cumulative)
        }
        return running
    }
}
