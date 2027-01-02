import Foundation

/// The day tracking starts, and what was in each bank account as it began. Bank activity from before then is left out: the
/// starting balances already include it.
enum TrackingStart {
    /// "2027-01-01": January 1 of this year until a start has been saved.
    static func day(_ saved: String?, now: Date = .now, calendar: Calendar = .books) -> String {
        if let saved, date(saved, calendar: calendar) != nil { return saved }
        return String(format: "%04d-01-01", calendar.component(.year, from: now))
    }
    /// Bank dates are written the same way, so they compare as text.
    static func includes(_ bankDate: String, from start: String) -> Bool { bankDate >= start }
    static func date(_ day: String, calendar: Calendar = .books) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        return parts.count == 3 ? calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)) : nil
    }
    /// Money that was there when tracking began arrived before it: it's dated the day before.
    static func dayBefore(_ start: String, calendar: Calendar = .books) -> Date? { date(start, calendar: calendar).flatMap { calendar.date(byAdding: .day, value: -1, to: $0) } }
}

enum OpeningMoney {
    /// `incomeKind` of the entry for money that was there when tracking began. It isn't pay: only the money carried into the first
    /// month counts it, never income, taxes or an average.
    static let kind = LedgerEntry.openingKind
    /// How long a balance worked out by the app is corrected as earlier purchases post.
    static let settling: TimeInterval = 10 * 86_400

    /// What an account held as `start` began: its balance now with everything since taken back out. Bank amounts are positive for money
    /// out, and a debt's balance is what's owed.
    static func balance(now current: Double, isDebt: Bool, posted: [(date: String, amount: Double)], start: String) -> Double {
        let since = posted.filter { TrackingStart.includes($0.date, from: start) }.reduce(0) { $0 + $1.amount }
        return ((current + (isDebt ? -since : since)) * 100).rounded() / 100
    }
    /// Whether the history reaches back to the start, so nothing since then is missing. A bank gives at least a month.
    static func canWorkBack(to start: String, earliest: String?, now: Date, calendar: Calendar = .books) -> Bool {
        guard let first = TrackingStart.date(start, calendar: calendar) else { return false }
        return now.timeIntervalSince(first) < 28 * 86_400 || earliest.map { $0 < start } ?? false
    }
    /// What the chosen accounts come to: money there, less what was owed on chosen cards.
    static func total(_ chosen: [(balance: Double, isDebt: Bool)]) -> Double {
        max(0, (chosen.reduce(0) { $0 + ($1.isDebt ? -$1.balance : $1.balance) } * 100).rounded() / 100)
    }
}

/// A year's money so far, for Reports.
struct YearSoFar: Equatable {
    struct Line: Equatable, Identifiable { var id: String { name }; let name: String, amount: Double }
    var earned = 0.0, businessCosts = 0.0, paidYourself = 0.0, personalSpending = 0.0
    /// Most first. Refunds are taken off.
    var business: [Line] = [], personal: [Line] = []
    var isEmpty: Bool { earned == 0 && paidYourself == 0 && business.isEmpty && personal.isEmpty }

    /// - Parameter entries: only those that have happened (`posted`).
    init(_ entries: [LedgerEntry], year: Int, calendar: Calendar = .books) {
        let mine = entries.filter { calendar.component(.year, from: $0.date) == year }
        func lines(_ rows: [LedgerEntry]) -> [Line] {
            Dictionary(grouping: rows, by: \.category).map { Line(name: $0.key, amount: $0.value.total) }.filter { abs($0.amount) > 0.005 }.sorted { ($1.amount, $0.name) < ($0.amount, $1.name) }
        }
        let costs = mine.filter(\.isBusinessExpense), spending = mine.filter(\.isPersonalExpense)
        earned = mine.filter(\.isGross).total; paidYourself = mine.filter(\.isNet).total
        businessCosts = costs.total; personalSpending = spending.total
        business = lines(costs); personal = lines(spending)
    }
}
