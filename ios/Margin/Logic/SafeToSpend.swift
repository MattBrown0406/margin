import Foundation

/// How much of a month's flexible budget received money pays for. The plan's other lines come first, as in Assign Net.
struct FlexibleFunding: Codable, Equatable {
    /// The part of the month's flexible budget that money already received covers.
    var limit: Double
    /// Pay the month's plan is still waiting for.
    var awaitingPay: Double
    /// What the plan lacks because this month's money went past it: a bill higher than its line, next month's bill paid now, or extra
    /// saved. Nil in snapshots saved before this field.
    var beyondPlan: Double? = nil

    /// Last month's unspent money beyond what this month's paycheck from the buffer already gave back.
    static func unspent(_ unspent: Double, net: Double, paycheck: Double) -> Double { max(net + max(0, unspent), paycheck) - max(net, paycheck) }

    /// - Parameters:
    ///   - planned: what the plan needs from Net this month. inHand: Net received for it, less what was saved beyond it.
    ///   - overspent: what has gone past the plan (a bill higher than its line, say): the rest of the plan can't use it.
    ///   - unspent: what last month's plan left unspent, which can pay for this month's first days.
    ///   - assigned: Net already assigned to everyday spending, which is there whatever else is waiting, as far as it's still here.
    ///   - saved: what was saved beyond the plan (already out of `inHand`).
    ///   - elsewhere: what this month's other lines have really had: paid, or assigned if that's more (`SpokenFor`).
    static func of(flexible: Double, planned: Double, inHand: Double, overspent: Double = 0, saved: Double = 0, unspent: Double, assigned: Double, elsewhere: Double = 0) -> FlexibleFunding {
        let awaiting = min(max(0, planned), max(0, planned - inHand + max(0, overspent) - max(0, unspent))), waiting = awaiting > 0.005 ? awaiting : 0
        let beyond = min(waiting, max(0, overspent) + max(0, saved)), kept = min(assigned, max(0, inHand + saved + max(0, unspent) - elsewhere))
        return FlexibleFunding(limit: min(flexible, max(0, flexible - waiting, kept)), awaitingPay: waiting - beyond, beyondPlan: beyond > 0.005 ? beyond : nil)
    }
}

/// Today's spending allowance from the flexible budget, never more than received money pays for. The allowance is fixed at
/// the start of the day; spending today draws it down dollar for dollar instead of being spread across the rest of the month.
struct SafeToSpend: Equatable {
    var safeToday: Double
    var dailyAllowance: Double
    var spentToday: Double
    /// Left of the flexible budget, whether or not the pay for it has arrived.
    var flexibleLeft: Double
    var flexibleLimit: Double
    var daysLeft: Int
    /// Left of the part received money pays for (`FlexibleFunding`); unlimited when no pay has been recorded to go by.
    var fundedLeft: Double = .infinity
    /// Pay the month's plan is still waiting for, and what it lacks because money went past it (`FlexibleFunding`).
    var awaitingPay: Double = 0
    var beyondPlan: Double = 0

    /// Flexible money that's really here.
    var flexibleHere: Double { min(flexibleLeft, fundedLeft) }
    /// Waiting for pay is holding today's amount down.
    var isHeldBack: Bool { flexibleHere < flexibleLeft - 0.005 }
    var planLacks: Double { awaitingPay + beyondPlan }
    /// Why the plan isn't covered: "$400 of December’s plan is still waiting for pay".
    func reason(_ plan: String) -> String {
        let pay = awaitingPay > 0.005 ? "\(awaitingPay.money) of \(plan) is still waiting for pay" : nil
        let past = beyondPlan > 0.005 ? "\(beyondPlan.money) has gone past \(pay == nil ? plan : "it")" : nil
        return [pay, past].compactMap { $0 }.joined(separator: " and ")
    }

    /// - Parameter funding: nil for someone who has never recorded Net, who has only the plan to go by.
    static func compute(entries: [LedgerEntry], lines: [PlanLine], funding: FlexibleFunding? = nil, now: Date, calendar: Calendar = .books) -> SafeToSpend {
        let flexibleNames = Set(lines.filter(\.isFlexible).map(\.name))
        let limit = lines.filter(\.isFlexible).reduce(0) { $0 + $1.monthlyLimit }
        let tomorrow = calendar.endOfDay(for: now)
        // Reserve known future purchases, but a future refund cannot fund anything today.
        let month = calendar.startOfMonth(for: now)
        let spending = entries.matchingRefunds(calendar: calendar).filter { $0.isPersonalExpense && flexibleNames.contains($0.category) && calendar.isSameMonth($0.date, now) && !$0.undoesPurchase(before: month)
            && ($0.amount > 0 || $0.date < tomorrow) }
        let today = spending.filter { calendar.isDate($0.date, inSameDayAs: now) }.total
        return make(limit: limit, spentBeforeToday: spending.total - today, spentToday: today, funding: funding, now: now, calendar: calendar)
    }

    static func make(limit: Double, spentBeforeToday: Double, spentToday: Double, funding: FlexibleFunding? = nil, now: Date, calendar: Calendar = .books) -> SafeToSpend {
        let daysInMonth = calendar.range(of: .day, in: .month, for: now)?.count ?? 30
        let daysLeft = max(1, daysInMonth - calendar.component(.day, from: now) + 1)
        // Like everything else here, never more than received money pays for.
        let before = max(0, spentBeforeToday)
        let allowance = max(0, min((limit - before) / Double(daysLeft), funding.map { $0.limit - before } ?? .infinity))
        // Refunds of earlier months' purchases can't make the month's budget bigger than it is; what they give back is Net again.
        let spent = max(0, spentBeforeToday + spentToday), flexibleLeft = max(0, limit - spent)
        let funded = funding.map { max(0, $0.limit - spent) } ?? .infinity
        // Never more than what's actually left (a refund today can push allowance − spentToday above it), or here.
        return SafeToSpend(safeToday: min(flexibleLeft, funded, max(0, allowance - spentToday)), dailyAllowance: allowance, spentToday: spentToday,
                           flexibleLeft: flexibleLeft, flexibleLimit: limit, daysLeft: daysLeft, fundedLeft: funded, awaitingPay: funding?.awaitingPay ?? 0, beyondPlan: funding?.beyondPlan ?? 0)
    }
}

/// What the app shares with the widget through the App Group. It carries the inputs rather than the
/// answer, so the widget can roll the allowance over at midnight without the app running.
struct WidgetSnapshot: Codable, Equatable {
    static let appGroup = "group.com.mattbrown.margin"
    static let defaultsKey = "margin.widgetSnapshot"
    /// Set in the App Group while the app lock keeps amounts out of the widget.
    static let hiddenKey = "margin.hideAmounts"

    struct ScheduledSpend: Codable, Equatable {
        var day: Int
        var purchases: Double
        var refunds: Double
    }
    var scheduled: [ScheduledSpend]?
    var monthStart: Date
    var day: Date
    /// "2026-10-05". `day` is midnight where it was recorded, which is the day (and maybe the month) before for someone
    /// who has since travelled west. Nil in snapshots saved before this field.
    var dayKey: String?
    var flexibleLimit: Double
    var spentBeforeToday: Double
    var spentToday: Double
    /// Nil when no pay has been recorded, and in snapshots saved before this field.
    var funding: FlexibleFunding?
    /// The same from the days later this month that recorded Net is dated for.
    struct LaterFunding: Codable, Equatable { var day: Int; var funding: FlexibleFunding }
    var laterFunding: [LaterFunding]?

    init(entries: [LedgerEntry], lines: [PlanLine], funding: FlexibleFunding? = nil, laterFunding: [LaterFunding] = [], now: Date, calendar: Calendar = .books) {
        self.funding = funding; self.laterFunding = laterFunding.isEmpty ? nil : laterFunding
        let safe = SafeToSpend.compute(entries: entries, lines: lines, funding: funding, now: now, calendar: calendar)
        monthStart = calendar.startOfMonth(for: now); day = calendar.startOfDay(for: now)
        dayKey = calendar.dayKey(for: now)
        flexibleLimit = safe.flexibleLimit; spentToday = safe.spentToday
        // From the entries, not limit − flexibleLeft: flexibleLeft stops at 0, which would understate an overspend.
        let flexibleNames = Set(lines.filter(\.isFlexible).map(\.name))
        let tomorrow = calendar.endOfDay(for: now)
        let month = calendar.startOfMonth(for: now)
        let spending = entries.matchingRefunds(calendar: calendar).filter { $0.isPersonalExpense && flexibleNames.contains($0.category) && calendar.isSameMonth($0.date, now) && !$0.undoesPurchase(before: month) }
        spentBeforeToday = spending.filter { $0.amount > 0 || $0.date < tomorrow }.total - safe.spentToday
        scheduled = Dictionary(grouping: spending.filter { $0.date >= tomorrow }) { calendar.component(.day, from: $0.date) }
            .map { key, rows in ScheduledSpend(day: key, purchases: rows.filter { $0.amount > 0 }.total, refunds: rows.filter { $0.amount < 0 }.total) }
            .sorted { $0.day < $1.day }
    }

    /// The allowance at `now`, or nil when the snapshot is from another month (the app must refresh it).
    func safeToSpend(at now: Date, calendar: Calendar = .books) -> SafeToSpend? {
        let recorded = key(calendar), today = calendar.dayKey(for: now)
        guard recorded.prefix(7) == today.prefix(7) else { return nil }
        if recorded == today { return .make(limit: flexibleLimit, spentBeforeToday: spentBeforeToday, spentToday: spentToday, funding: funding, now: now, calendar: calendar) }
        guard today > recorded else { return nil }
        let number = calendar.component(.day, from: now)
        let due = scheduled?.first { $0.day == number }
        let funding = laterFunding?.last { $0.day <= number }?.funding ?? self.funding
        let pastCredits = scheduled?.filter { $0.day < number }.reduce(0) { $0 + $1.refunds } ?? 0
        let before = spentBeforeToday + spentToday + pastCredits - (due?.purchases ?? 0)
        return .make(limit: flexibleLimit, spentBeforeToday: before, spentToday: (due?.purchases ?? 0) + (due?.refunds ?? 0), funding: funding, now: now, calendar: calendar)
    }

    private func key(_ calendar: Calendar) -> String { dayKey ?? calendar.dayKey(for: day) }
    func isFor(_ date: Date, calendar: Calendar = .books) -> Bool { key(calendar) == calendar.dayKey(for: date) }

    static func load(from defaults: UserDefaults?) -> WidgetSnapshot? {
        defaults?.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(WidgetSnapshot.self, from: $0) }
    }
    static func previous(from defaults: UserDefaults?) -> WidgetSnapshot? {
        defaults?.data(forKey: defaultsKey + ".previous").flatMap { try? JSONDecoder().decode(WidgetSnapshot.self, from: $0) }
    }
    func save(to defaults: UserDefaults?) {
        if let data = defaults?.data(forKey: Self.defaultsKey),
           let last = try? JSONDecoder().decode(Self.self, from: data), last.key(.books) < key(.books) {
            defaults?.set(data, forKey: Self.defaultsKey + ".previous")
        }
        if let data = try? JSONEncoder().encode(self) { defaults?.set(data, forKey: Self.defaultsKey) }
    }
}
