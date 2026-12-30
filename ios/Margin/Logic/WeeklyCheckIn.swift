import Foundation

/// One week of personal spending, told kindly. Only what the person marked as not necessary is called that; entries nobody
/// was asked about (bank imports) count as the rest.
struct WeekSummary: Equatable {
    struct Purchase: Equatable {
        var entry: LedgerEntry
        var necessary: Bool
    }
    var start: Date
    /// The first moment after the week.
    var end: Date
    var spent: Double
    var notNecessary: Double
    var notNecessaryCount: Int
    var count: Int
    /// Where most of it went.
    var topCategory: (name: String, amount: Double)?
    var weekBefore: Double
    var letGo: (count: Int, amount: Double)

    static func == (a: WeekSummary, b: WeekSummary) -> Bool {
        a.start == b.start && a.end == b.end && a.spent == b.spent && a.notNecessary == b.notNecessary && a.notNecessaryCount == b.notNecessaryCount
            && a.count == b.count && a.topCategory?.name == b.topCategory?.name && a.topCategory?.amount == b.topCategory?.amount
            && a.weekBefore == b.weekBefore && a.letGo == b.letGo
    }

    var headline: String {
        if count == 0 { return "No personal spending recorded this week." }
        if spent < -0.005 { return "More came back in refunds than went out this week." }
        if spent <= 0.005 { return "As much came back in refunds as went out this week." }
        if notNecessaryCount == 0 || notNecessary <= 0.005 { return "You spent \(spent.money) this week." }
        // A refund of something necessary can leave less than the nice-to-haves came to.
        if notNecessary > spent + 0.005 { return "You spent \(spent.money) this week after refunds, with \(notNecessary.money) going to things that were nice to have." }
        return "You spent \(spent.money) this week, \(notNecessary.money) of it on things that were nice to have."
    }
    var note: String {
        if count == 0 { return "If that’s right, enjoy the quiet week. If not, there’s no rush: add things whenever you like." }
        if notNecessaryCount == 0 { return "Nothing was marked as nice to have. Room for a treat is part of a good plan too." }
        return "Nice-to-haves belong in a plan. This is only here so you can decide whether they felt worth it."
    }
}

enum WeeklyCheckIn {
    /// The week containing `day`, starting on the calendar's first weekday.
    static func week(containing day: Date, calendar: Calendar = .current) -> DateInterval {
        calendar.dateInterval(of: .weekOfYear, for: day) ?? DateInterval(start: calendar.startOfDay(for: day), duration: 7 * 86_400)
    }
    static func week(before week: DateInterval, calendar: Calendar = .current) -> DateInterval {
        self.week(containing: calendar.date(byAdding: .day, value: -3, to: week.start) ?? week.start, calendar: calendar)
    }

    /// - Parameters:
    ///   - purchases: whole entries (a split purchase is one purchase).
    ///   - byCategory: the same entries with splits expanded, for where the money went.
    static func summary(purchases: [WeekSummary.Purchase], byCategory: [LedgerEntry], pauses: [(status: String, amount: Double, decidedAt: Date?)],
                        week: DateInterval, now: Date, calendar: Calendar = .current) -> WeekSummary {
        // An entry dated later than today hasn't happened yet.
        let end = min(week.end, calendar.endOfDay(for: now)), before = self.week(before: week, calendar: calendar)
        let inWeek = purchases.filter { $0.entry.isPersonalExpense && $0.entry.date >= week.start && $0.entry.date < end }
        let extra = inWeek.filter { !$0.necessary }
        let totals = Dictionary(byCategory.filter { $0.isPersonalExpense && $0.date >= week.start && $0.date < end }.map { ($0.category, $0.amount) }, uniquingKeysWith: +)
        let top = totals.filter { $0.value > 0.005 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.first
        func cents(_ value: Double) -> Double { (value * 100).rounded() / 100 }
        return WeekSummary(start: week.start, end: week.end, spent: cents(inWeek.reduce(0) { $0 + $1.entry.amount }), notNecessary: cents(max(0, extra.reduce(0) { $0 + $1.entry.amount })),
                           notNecessaryCount: extra.filter { $0.entry.amount > 0 }.count, count: inWeek.count, topCategory: top.map { ($0.key, cents($0.value)) },
                           weekBefore: cents(purchases.filter { $0.entry.isPersonalExpense && $0.entry.date >= before.start && $0.entry.date < before.end }.reduce(0) { $0 + $1.entry.amount }),
                           letGo: PausePolicy.kept(pauses, from: week.start, to: week.end))
    }

    /// When the next check-in reminder goes out: 9 AM on the first day of a new week, about the week just ended.
    static func nextReminder(now: Date, calendar: Calendar = .current) -> Date? {
        let start = week(containing: now, calendar: calendar).start
        func at9(_ day: Date) -> Date? { calendar.date(bySettingHour: ReminderSchedule.hour, minute: 0, second: 0, of: day) }
        if let today = at9(start), today > now { return today }
        return calendar.date(byAdding: .weekOfYear, value: 1, to: start).flatMap(at9)
    }
}
