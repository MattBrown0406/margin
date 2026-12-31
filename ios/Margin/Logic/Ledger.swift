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
    /// For a refund: when the purchase it undoes was made (`matchingRefunds`), or its own date if none was found.
    var refundOf: Date? = nil

    var isGross: Bool { isIncome && incomeKind == "gross" }
    var isNet: Bool { isIncome && incomeKind == "net" }
    var isPersonalExpense: Bool { !isIncome && ledgerScope == "personal" }
    var isBusinessExpense: Bool { !isIncome && ledgerScope == "business" }
    /// A refund of something bought before `start`. It isn't this month's spending undone; it's money coming back (`NetCarry`).
    func undoesPurchase(before start: Date) -> Bool { amount < 0 && !isIncome && (refundOf.map { $0 < start } ?? false) }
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
    /// The person's calendar for everything kept or worked out by month and year. Saved months ("2026-10") and tax years are
    /// Gregorian, whatever calendar the phone shows dates in: a Buddhist one calls 2026 the year 2569.
    static var books: Calendar {
        let mine = Calendar.current
        guard mine.identifier != .gregorian else { return mine }
        var books = Calendar(identifier: .gregorian)
        books.timeZone = mine.timeZone; books.locale = mine.locale; books.firstWeekday = mine.firstWeekday
        return books
    }
    func startOfMonth(for date: Date) -> Date { dateInterval(of: .month, for: date)?.start ?? startOfDay(for: date) }
    func isSameMonth(_ a: Date, _ b: Date) -> Bool { isDate(a, equalTo: b, toGranularity: .month) }
    /// Months from the start of `from`'s month to the start of `to`'s month (negative if earlier).
    func monthsBetween(_ from: Date, _ to: Date) -> Int { dateComponents([.month], from: startOfMonth(for: from), to: startOfMonth(for: to)).month ?? 0 }
    /// A date's words ("December", "Jan 3") in this calendar's time zone. `formatted` alone uses the device's, where
    /// midnight on the 1st can be the month before.
    func text(_ date: Date, _ style: Date.FormatStyle) -> String {
        var style = style; style.timeZone = timeZone
        return date.formatted(style)
    }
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
    func posted(through day: Date, calendar: Calendar = .books) -> [LedgerEntry] {
        let end = calendar.endOfDay(for: day)
        return filter { $0.date < end }
    }

    /// By category, refunds of this month's own purchases taken off.
    func personalSpendingThisMonth(through day: Date, calendar: Calendar = .books) -> [String: Double] {
        let start = calendar.startOfMonth(for: day)
        return Array(self).matchingRefunds(calendar: calendar).posted(through: day, calendar: calendar).reduce(into: [:]) { totals, entry in
            if entry.isPersonalExpense && entry.date >= start && !entry.undoesPurchase(before: start) { totals[entry.category, default: 0] += entry.amount }
        }
    }

    var total: Double { reduce(0) { $0 + $1.amount } }
}

private struct Refundable { let date: Date; let title: String; let amount: Double; var left: Double; let month: Date }

extension Array where Element == LedgerEntry {
    /// Works out which purchase each personal refund undoes: one in the same category on or before its day, by title and amount
    /// if it can, else the latest big enough, else the latest ones together (the refund is then in parts).
    func matchingRefunds(calendar: Calendar = .books) -> [LedgerEntry] {
        let refunds = indices.filter { self[$0].isPersonalExpense && self[$0].amount < 0 && self[$0].refundOf == nil }
        guard !refunds.isEmpty else { return self }
        func plain(_ title: String) -> String { title.trimmingCharacters(in: .whitespaces).lowercased() }
        let names = Set(refunds.map { self[$0].category })
        var purchases = Dictionary(grouping: filter { $0.isPersonalExpense && $0.amount > 0 && names.contains($0.category) }, by: \.category)
            .mapValues { $0.sorted { $0.date < $1.date }.map { Refundable(date: $0.date, title: plain($0.title), amount: $0.amount, left: $0.amount, month: calendar.startOfMonth(for: $0.date)) } }
        var parts: [Int: [LedgerEntry]] = [:]
        for index in refunds.sorted(by: { self[$0].date < self[$1].date }) {
            let entry = self[index], title = plain(entry.title), end = calendar.endOfDay(for: entry.date)
            var list = purchases[entry.category] ?? [], amount = -entry.amount, found: [LedgerEntry] = []
            func take(_ index: Int, _ part: Double) {
                list[index].left -= part; amount -= part
                var piece = entry; piece.amount = -part; piece.refundOf = list[index].date; found.append(piece)
            }
            let before = list.indices.filter { list[$0].date < end && list[$0].left > 0.005 }, whole = before.filter { list[$0].left >= amount - 0.005 }
            func exact(_ index: Int) -> Bool { abs(list[index].amount - amount) < 0.005 }
            let named = whole.filter { list[$0].title == title }
            /// Paid twice in one month: the likelier one to be returned.
            let times = Dictionary(before.filter { list[$0].title == title && exact($0) }.map { (list[$0].month, 1) }, uniquingKeysWith: +)
            func twice(_ index: Int) -> Bool { exact(index) && times[list[index].month, default: 0] > 1 }
            let best: Int? = named.last(where: twice) ?? named.last(where: exact) ?? named.last
            if let best = best ?? whole.last(where: exact) ?? whole.last { take(best, Swift.min(amount, list[best].left)) }
            else { for index in before.reversed() where amount > 0.005 { take(index, Swift.min(amount, list[index].left)) } }
            if amount > 0.005 { var rest = entry; rest.amount = -amount; rest.refundOf = entry.date; found.append(rest) }
            purchases[entry.category] = list; parts[index] = found
        }
        return indices.flatMap { parts[$0] ?? [self[$0]] }
    }
}
