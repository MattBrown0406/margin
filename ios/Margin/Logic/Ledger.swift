import Foundation

/// A plain copy of one ledger entry. Money logic works on these instead of SwiftData models so it can be
/// unit-tested (`swift test` at the repo root) and shared with the widget extension.
struct LedgerEntry: Equatable {
    var date: Date
    var amount: Double
    var category: String
    var isIncome: Bool
    var ledgerScope: String
    var incomeKind: String? = nil
    var jobID: UUID? = nil
    var title: String = ""

    var isGross: Bool { isIncome && incomeKind == "gross" }
    var isNet: Bool { isIncome && incomeKind == "net" }
    var isPersonalExpense: Bool { !isIncome && ledgerScope == "personal" }
    var isBusinessExpense: Bool { !isIncome && ledgerScope == "business" }
}

/// One budget line as the money logic sees it.
struct PlanLine: Equatable {
    var name: String
    var monthlyLimit: Double
    var isFlexible: Bool
    var dueDay: Int? = nil
    var isFund: Bool = false
}

extension Calendar {
    func startOfMonth(for date: Date) -> Date { dateInterval(of: .month, for: date)?.start ?? startOfDay(for: date) }
    func isSameMonth(_ a: Date, _ b: Date) -> Bool { isDate(a, equalTo: b, toGranularity: .month) }
    /// Months from the start of `from`'s month to the start of `to`'s month (negative if earlier).
    func monthsBetween(_ from: Date, _ to: Date) -> Int { dateComponents([.month], from: startOfMonth(for: from), to: startOfMonth(for: to)).month ?? 0 }
    /// The first moment of the next day: "today or earlier" for entries stored at a time of day (bank imports are noon).
    func endOfDay(for date: Date) -> Date { dateInterval(of: .day, for: date)?.end ?? date }
    /// How a day the person picked is stored: around noon, so it's still that day (and month, and tax year) once the
    /// phone is in a time zone up to about 11 hours away. A dinner logged at 10 PM would otherwise move to the next day
    /// after a flight east. The time it was logged is squeezed into half an hour either side of noon, which keeps a day's order.
    func entryDate(for date: Date) -> Date {
        let start = startOfDay(for: date)
        guard let noon = self.date(bySettingHour: 12, minute: 0, second: 0, of: start) else { return date }
        return noon.addingTimeInterval(date.timeIntervalSince(noon) / 24)
    }
    /// "2026-10": a month that reads the same in every time zone (a stored "midnight on the 1st" moves to the
    /// previous month for someone further west).
    func monthKey(for date: Date) -> String {
        let parts = dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }
    /// The start of a month saved as "2026-10", here: a saved "midnight on the 1st" is the month before further west.
    func startOfMonth(key: String) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        return parts.count == 2 ? date(from: DateComponents(year: parts[0], month: parts[1], day: 1)) : nil
    }
    /// "2026-10-05": a day that reads the same in every time zone.
    func dayKey(for date: Date) -> String { monthKey(for: date) + String(format: "-%02d", component(.day, from: date)) }
}

extension Sequence where Element == LedgerEntry {
    func posted(through day: Date, calendar: Calendar = .current) -> [LedgerEntry] {
        let end = calendar.endOfDay(for: day)
        return filter { $0.date < end }
    }

    func personalSpendingThisMonth(through day: Date, calendar: Calendar = .current) -> [String: Double] {
        let start = calendar.startOfMonth(for: day)
        return posted(through: day, calendar: calendar).reduce(into: [:]) { totals, entry in
            if entry.isPersonalExpense && entry.date >= start { totals[entry.category, default: 0] += entry.amount }
        }
    }

    var total: Double { reduce(0) { $0 + $1.amount } }
}
