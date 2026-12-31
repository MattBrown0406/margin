import Foundation

/// How far money already received carries the plan, day by day. Booked work plays no part.
struct PlanCoverage: Equatable {
    /// The last day everything planned is covered. Nil when it doesn't reach today.
    var through: Date?
    /// The first month that isn't fully covered, and what it still needs. Nil when every month looked at is covered.
    var nextMonth: Date?
    var needed = 0.0
    /// The part of `nextMonth`'s plan that is covered, and the whole of it.
    var covered = 0.0
    var planned = 0.0
    /// The part of `needed` that's because this month's money went past the plan, spent or saved, rather than pay still to come.
    var beyondPlan = 0.0

    /// - Parameter lines: the plan, for when in a month its money is needed: a line with a due day on that day, flexible lines
    ///   evenly, and anything else by the last day.
    static func compute(months: [ForecastMonth], lines: [PlanLine], taxLineName: String, paidAhead: [String: Double] = [:], now: Date, calendar: Calendar = .current) -> PlanCoverage {
        guard let last = months.last, lines.contains(where: { $0.monthlyLimit > 0 }) else { return PlanCoverage() }
        func lastDay(of month: Date) -> Date { calendar.date(byAdding: DateComponents(month: 1, day: -1), to: month) ?? month }
        guard let short = CashFlowForecast.firstUncovered(months) else { return PlanCoverage(through: lastDay(of: last.monthStart)) }
        let isFirst = short.monthStart == months.first?.monthStart
        var result = PlanCoverage(through: isFirst ? nil : calendar.date(byAdding: .day, value: -1, to: short.monthStart), nextMonth: short.monthStart,
                                  needed: short.stillNeeded, covered: short.covered, planned: short.planned, beyondPlan: min(short.stillNeeded, short.saved + short.overspent))
        let days = calendar.range(of: .day, in: .month, for: short.monthStart)?.count ?? 30, ahead = isFirst ? paidAhead : [:]
        var due = [Double](repeating: 0, count: days + 1)
        let whole = lines.reduce(0) { $0 + max(0, $1.monthlyLimit) }
        // What tax set aside from Gross covers comes off the tax line.
        var fromGross = max(0, whole - ahead.values.reduce(0, +) - short.planned)
        for line in lines {
            var amount = max(0, line.monthlyLimit - (ahead[line.name] ?? 0))
            if line.name.caseInsensitiveCompare(taxLineName) == .orderedSame { let less = min(amount, fromGross); amount -= less; fromGross -= less }
            if let day = line.dueDay { due[min(max(1, day), days)] += amount }
            else if line.isFlexible { for day in 1...days { due[day] += amount / Double(days) } }
            else { due[days] += amount }
        }
        var left = short.covered, day = 0
        while day < days, left - due[day + 1] >= -0.005 { left -= due[day + 1]; day += 1 }
        if day > 0, let date = calendar.date(byAdding: .day, value: day - 1, to: short.monthStart), date >= calendar.startOfDay(for: now) { result.through = date }
        return result
    }

    private func name(_ month: Date, _ now: Date, _ calendar: Calendar) -> String {
        calendar.component(.year, from: month) == calendar.component(.year, from: now) ? calendar.text(month, .dateTime.month(.wide)) : calendar.text(month, .dateTime.month(.wide).year())
    }
    func headline(now: Date, calendar: Calendar = .current) -> String {
        guard let through else {
            guard let nextMonth else { return "Add a budget to see how far your pay goes." }
            if beyondPlan > 0.005 { return "\(beyondPlan.money) has gone past \(name(nextMonth, now, calendar))’s plan." }
            return "You’ve received \(covered.money) of the \(planned.money) \(name(nextMonth, now, calendar)) needs."
        }
        let endsMonth = !calendar.isSameMonth(through, calendar.date(byAdding: .day, value: 1, to: through) ?? through)
        return "What you’ve received covers your plan through \(endsMonth ? name(through, now, calendar) : calendar.text(through, .dateTime.month(.wide).day()))."
    }
    /// What comes after that, without booked work.
    func detail(now: Date, calendar: Calendar = .current) -> String? {
        guard let nextMonth, needed > 0.005 else { return nil }
        if through == nil { return "\(needed.money) more to cover the month." }
        return "\(covered > 0.005 ? "The rest of " : "")\(name(nextMonth, now, calendar)) needs \(needed.money)\(covered > 0.005 ? " more" : "")." + (beyondPlan > 0.005 ? " \(beyondPlan.money) has gone past its plan." : "")
    }
}
