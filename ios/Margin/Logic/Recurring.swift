import Foundation

/// A charge that repeats on a schedule: a subscription, a utility, a membership.
struct RecurringCharge: Equatable, Identifiable {
    enum Cadence: String, Equatable, CaseIterable {
        case weekly, biweekly, monthly, quarterly, annual
        /// Typical gap in days and the tolerance either side.
        var days: (typical: Double, tolerance: Double) {
            switch self {
            case .weekly: (7, 1.5); case .biweekly: (14, 2.5); case .monthly: (30.4, 4); case .quarterly: (91, 8); case .annual: (365, 12)
            }
        }
        var perMonth: Double {
            switch self { case .weekly: 52.0 / 12; case .biweekly: 26.0 / 12; case .monthly: 1; case .quarterly: 1.0 / 3; case .annual: 1.0 / 12 }
        }
        var title: String { rawValue.capitalized }
        /// Fewer occurrences are enough to trust a long cadence.
        var minimumCharges: Int { self == .quarterly || self == .annual ? 2 : 3 }
    }

    /// A merchant may have independent subscriptions in each ledger.
    var id: String { "\(ledgerScope)|\(key)" }
    var key: String
    var name: String
    var ledgerScope: String
    var category: String
    var cadence: Cadence
    var lastDate: Date
    var lastAmount: Double
    var typicalAmount: Double
    var nextDate: Date
    var count: Int
    /// Set when the latest charge is higher than the one before it.
    var previousAmount: Double?
    /// The amount barely varies, so it's likely a subscription rather than a metered bill.
    var isFixedAmount: Bool
    /// Overdue by more than half a cycle: it may have been cancelled.
    var mayHaveStopped: Bool
    /// The day of the month it's usually charged, which a short month can't change (the 31st, after a charge on February 28).
    var usualDay: Int? = nil
    /// What the next charge is likely to be: the latest price once it has settled or gone up, otherwise what's typical.
    var currentAmount: Double? = nil

    var expectedAmount: Double { currentAmount ?? typicalAmount }
    var monthlyCost: Double { expectedAmount * cadence.perMonth }
    var priceIncrease: Double? { previousAmount.map { lastAmount - $0 } }
}

/// Something due between now and the next expected income.
struct UpcomingCharge: Equatable, Identifiable {
    var id: String { "\(name)|\(date.timeIntervalSince1970)" }
    var name: String
    var date: Date
    var amount: Double
    var isBudgetBill: Bool
    /// A bill whose due day has passed this month without a payment.
    var isOverdue: Bool = false
}

/// Which payments count toward a monthly bill.
enum BillPayments {
    /// A bill due the 1st is often paid on the 29th: a payment this many days before the due date, in the month before,
    /// is for this bill. (It would otherwise be at least 18 days late for the last one.)
    static let earlyDays = 10

    /// Paid in the month before `month`, close enough to the due date to be for the bill due in `month`. At least half the
    /// planned amount, so a small charge in the same category isn't taken for the bill.
    static func early(_ category: String, dueDay: Int, planned: Double, in month: Date, entries: [LedgerEntry], now: Date, calendar: Calendar = .books) -> Double {
        let start = calendar.startOfMonth(for: month), paid = total(category, from: window(dueDay, before: start, calendar), to: start, entries, now, calendar)
        return isPaid(paid, planned: planned) ? paid : 0
    }
    /// At least half of what's planned, since bills vary. Less than that is a part payment, or something small in the same category: the rest is still due.
    static func isPaid(_ paid: Double, planned: Double) -> Bool { paid > 0.005 && paid >= planned / 2 }

    /// Posted so far, net of refunds, toward the bill due in `month`: paid early, or paid that month — except a payment
    /// late in the month that's early for the next bill. A payment counts for one bill only.
    static func paid(_ category: String, dueDay: Int, planned: Double, in month: Date, entries: [LedgerEntry], now: Date, calendar: Calendar = .books) -> Double {
        let start = calendar.startOfMonth(for: month)
        guard let next = calendar.date(byAdding: .month, value: 1, to: start) else { return 0 }
        let all = early(category, dueDay: dueDay, planned: planned, in: month, entries: entries, now: now, calendar: calendar)
            + total(category, from: start, to: next, entries, now, calendar)
        let forNext = early(category, dueDay: dueDay, planned: planned, in: next, entries: entries, now: now, calendar: calendar)
        return forNext > 0 ? max(0, all - forNext) : all
    }

    /// Bills whose payment for next month has already been made, by name. Bills and reminders both go by this.
    static func paidEarly(_ bills: [(name: String, dueDay: Int, amount: Double, paidThisMonth: Bool)], entries: [LedgerEntry], now: Date, calendar: Calendar = .books) -> Set<String> {
        guard let next = calendar.date(byAdding: .month, value: 1, to: calendar.startOfMonth(for: now)) else { return [] }
        return Set(bills.filter { early($0.name, dueDay: $0.dueDay, planned: $0.amount, in: next, entries: entries, now: now, calendar: calendar) > 0 }.map(\.name))
    }

    private static func window(_ dueDay: Int, before start: Date, _ calendar: Calendar) -> Date {
        let days = calendar.range(of: .day, in: .month, for: start)?.count ?? 28
        return min(start, calendar.date(byAdding: .day, value: min(max(1, dueDay), days) - 1 - earlyDays, to: start) ?? start)
    }
    private static func total(_ category: String, from: Date, to: Date, _ entries: [LedgerEntry], _ now: Date, _ calendar: Calendar) -> Double {
        let end = min(to, calendar.endOfDay(for: now))
        // A refund undoes the payment it's for, whichever month that was in. (That's always one in its own category.)
        return entries.filter { $0.isPersonalExpense && $0.category == category }.matchingRefunds(calendar: calendar).filter { entry in
            let date = entry.amount < 0 ? entry.refundOf ?? entry.date : entry.date
            return date >= from && date < end && entry.date < calendar.endOfDay(for: now)
        }.total
    }
}

enum RecurringDetector {
    /// History older than this is ignored.
    static let lookbackDays = 400
    private static let noise: Set<String> = ["pos", "debit", "purchase", "ach", "recurring", "payment", "online", "www", "com", "inc", "llc", "co", "the", "card", "autopay", "bill", "pmt", "sq", "tst", "paypal"]

    /// "NETFLIX.COM 866-579" and "Netflix" share a key; digits, punctuation, and payment noise are dropped.
    static func merchantKey(_ title: String) -> String {
        let letters = String(title.lowercased().map { (c: Character) -> Character in c.isLetter ? c : " " })
        let words = letters.split(separator: " ").map(String.init)
        return words.filter { $0.count > 1 && !noise.contains($0) }.prefix(3).joined(separator: " ")
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted(); guard !sorted.isEmpty else { return 0 }
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    static func detect(entries: [LedgerEntry], now: Date, ignoredKeys: Set<String> = [], calendar: Calendar = .books) -> [RecurringCharge] {
        let since = calendar.date(byAdding: .day, value: -lookbackDays, to: now) ?? .distantPast
        let expenses = entries.filter { !$0.isIncome && $0.amount > 0 && $0.date >= since && $0.date < calendar.endOfDay(for: now) }
        var found: [RecurringCharge] = []
        struct Merchant: Hashable { let key: String; let scope: String }
        let groups = Dictionary(grouping: expenses) { Merchant(key: merchantKey($0.title), scope: $0.ledgerScope) }
        for (merchant, group) in groups {
            let key = merchant.key
            // Older dismissals stored just the merchant name and applied to both ledgers.
            guard !key.isEmpty, !ignoredKeys.contains(key), !ignoredKeys.contains("\(merchant.scope)|\(key)") else { continue }
            // One charge per day: a split purchase is all of its parts, a second charge the same day isn't a new cycle or a higher price.
            let byDay: [(day: Date, amount: Double, item: LedgerEntry, repeated: Bool)] = Dictionary(grouping: group) { calendar.startOfDay(for: $0.date) }
                .map { day, items in
                    let repeated = Set(items.map(\.category)).count < items.count
                    return (day: day, amount: repeated ? median(items.map(\.amount)) : items.total, item: items[0], repeated: repeated)
                }.sorted { $0.day < $1.day }
            guard byDay.count >= 2 else { continue }
            let gaps = zip(byDay, byDay.dropFirst()).map { $1.day.timeIntervalSince($0.day) / 86_400 }
            let gap = median(gaps)
            guard let cadence = RecurringCharge.Cadence.allCases.first(where: { abs(gap - $0.days.typical) <= $0.days.tolerance }),
                  byDay.count >= cadence.minimumCharges,
                  // Most gaps must fit the cadence, so a few random visits to the same shop don't count.
                  Double(gaps.filter { abs($0 - cadence.days.typical) <= cadence.days.tolerance }.count) >= Double(gaps.count) * 0.75
            else { continue }
            let amounts = byDay.map(\.amount), typical = median(amounts)
            guard typical > 0, let last = byDay.last else { continue }
            let previous = byDay.count >= 2 ? byDay[byDay.count - 2].amount : nil
            let dayOf = { (date: Date) in calendar.component(.day, from: date) }, latestDay = byDay.map { dayOf($0.day) }.max() ?? dayOf(last.day)
            let endsMonth = calendar.date(byAdding: .day, value: 1, to: last.day).map { !calendar.isSameMonth($0, last.day) } ?? false
            let usualDay = [.weekly, .biweekly].contains(cadence) || !(endsMonth || dayOf(last.day) == latestDay) ? nil : latestDay
            let next = advance(last.day, by: cadence, on: usualDay, calendar: calendar) ?? last.day
            let overdueDays = now.timeIntervalSince(next) / 86_400
            // Only a price that had been steady can go up; a metered bill just varies.
            let earlier = amounts.dropLast(), usual = median(Array(earlier))
            let steady = (earlier.count >= 3 || cadence == .annual) && earlier.allSatisfy { abs($0 - usual) <= max(0.5, usual * 0.05) }
            let increased = steady && !last.repeated && previous.map { last.amount - $0 > max(1, $0 * 0.02) } ?? false
            let settled = !last.repeated && previous.map { abs(last.amount - $0) <= max(0.5, $0 * 0.05) } ?? false
            found.append(RecurringCharge(key: key, name: last.item.title.trimmingCharacters(in: .whitespacesAndNewlines), ledgerScope: last.item.ledgerScope,
                                         category: last.item.category, cadence: cadence, lastDate: last.day, lastAmount: last.amount, typicalAmount: typical,
                                         nextDate: next, count: byDay.count, previousAmount: increased ? previous : nil,
                                         isFixedAmount: amounts.allSatisfy { abs($0 - typical) <= max(0.5, typical * 0.05) },
                                         mayHaveStopped: overdueDays > cadence.days.typical / 2, usualDay: usualDay,
                                         currentAmount: increased || settled ? last.amount : nil))
        }
        return found.sorted { $0.monthlyCost > $1.monthlyCost }
    }

    /// The occurrence `times` cycles after `date` for a cadence. Counted from one date rather than step by step, so a
    /// charge on the 31st is back on the 31st after a shorter month.
    static func advance(_ date: Date, by cadence: RecurringCharge.Cadence, times: Int = 1, on day: Int? = nil, calendar: Calendar) -> Date? {
        if let day, let date = advance(date, by: cadence, times: times, calendar: calendar), let days = calendar.range(of: .day, in: .month, for: date)?.count {
            return calendar.date(byAdding: .day, value: min(day, days) - 1, to: calendar.startOfMonth(for: date))
        }
        return switch cadence {
        case .weekly: calendar.date(byAdding: .day, value: 7 * times, to: date)
        case .biweekly: calendar.date(byAdding: .day, value: 14 * times, to: date)
        case .monthly: calendar.date(byAdding: .month, value: times, to: date)
        case .quarterly: calendar.date(byAdding: .month, value: 3 * times, to: date)
        case .annual: calendar.date(byAdding: .year, value: times, to: date)
        }
    }

    /// Everything due from today through `until`:
    /// - plan bills on their due day in each month of the window (this month's only if not paid yet; unpaid ones whose
    ///   day has passed come first, as overdue), a due day past the end of a short month falling on its last day;
    /// - every occurrence of each active personal recurring charge, a charge that's a little late (not stopped) shown today.
    /// A recurring charge in a listed bill's own category (the power company under Utilities) is that bill, or part of it, so
    /// it's left out rather than counted twice: the first such one each month (bills vary), and more of them (water, gas) as far
    /// as what's left of the bill covers them. One that falls just before the bill's due date counts as that bill too, even in
    /// the month before (`BillPayments.earlyDays`).
    /// - Parameter paidEarly: bills whose next month's payment has already been made.
    /// - Parameter entries: what's been paid. A part payment comes off its bill.
    static func upcoming(recurring: [RecurringCharge], bills: [(name: String, dueDay: Int, amount: Double, paidThisMonth: Bool)], paidEarly: Set<String> = [],
                         entries: [LedgerEntry] = [], now: Date, until: Date, calendar: Calendar = .books) -> [UpcomingCharge] {
        let today = calendar.startOfDay(for: now)
        guard until >= today else { return [] }
        var items: [UpcomingCharge] = [], listedBills: [(category: String, due: Date, rest: Double, isMatched: Bool)] = []
        var month = calendar.startOfMonth(for: now)
        while month <= until {
            let days = calendar.range(of: .day, in: .month, for: month)?.count ?? 28
            let isThisMonth = calendar.isSameMonth(month, now)
            let isNextMonth = calendar.monthsBetween(now, month) == 1
            for bill in bills where !(bill.paidThisMonth && isThisMonth) && !(isNextMonth && paidEarly.contains(bill.name)) {
                guard let due = calendar.date(byAdding: .day, value: min(max(1, bill.dueDay), days) - 1, to: month), due <= until else { continue }
                // Unpaid and already past its day this month: still owed, so it's listed (first) as overdue.
                let overdue = due < today
                guard !overdue || isThisMonth else { continue }
                let rest = bill.amount - max(0, BillPayments.paid(bill.name, dueDay: bill.dueDay, planned: bill.amount, in: month, entries: entries, now: now, calendar: calendar))
                guard rest > 0.005 else { continue }
                items.append(UpcomingCharge(name: bill.name, date: overdue ? today : due, amount: rest, isBudgetBill: true, isOverdue: overdue))
                listedBills.append((bill.name.lowercased(), due, rest, false))
            }
            guard let next = calendar.date(byAdding: .month, value: 1, to: month) else { break }
            month = next
        }
        // Business charges come out of the business account, not the money this list is about.
        for charge in recurring where !charge.mayHaveStopped && charge.ledgerScope == "personal" {
            var occurrence: Date? = charge.nextDate, first = true, guardCount = 0
            while let date = occurrence, date <= until, guardCount < 400 {
                guardCount += 1
                let shown: Date? = date >= today ? date : (first ? today : nil)
                first = false
                occurrence = advance(charge.nextDate, by: charge.cadence, times: guardCount, on: charge.usualDay, calendar: calendar)
                guard let shown else { continue }
                let same = listedBills.indices.filter { listedBills[$0].category == charge.category.lowercased() && (!listedBills[$0].isMatched || listedBills[$0].rest > 0.005) }
                func isThatMonths(_ bill: Int) -> Bool { calendar.isSameMonth(listedBills[bill].due, shown) }
                func isSoonAfter(_ bill: Int) -> Bool { (0...BillPayments.earlyDays).contains(calendar.dateComponents([.day], from: shown, to: listedBills[bill].due).day ?? -1) }
                // One that's more than what's left of this month's bill is more likely the whole of the next one, paid a little early.
                if let bill = same.first(where: { isThatMonths($0) && (!listedBills[$0].isMatched || listedBills[$0].rest >= charge.expectedAmount - 0.005) })
                    ?? same.first(where: { isSoonAfter($0) && !listedBills[$0].isMatched }) ?? same.first(where: isThatMonths) ?? same.first(where: isSoonAfter) {
                    let more = listedBills[bill].isMatched ? charge.expectedAmount - listedBills[bill].rest : 0
                    listedBills[bill].rest -= charge.expectedAmount; listedBills[bill].isMatched = true
                    if more > 0.005 { items.append(UpcomingCharge(name: charge.name, date: shown, amount: more, isBudgetBill: false)) }
                    continue
                }
                items.append(UpcomingCharge(name: charge.name, date: shown, amount: charge.expectedAmount, isBudgetBill: false))
            }
        }
        return items.sorted { ($0.isOverdue ? 0 : 1, $0.date, $0.name) < ($1.isOverdue ? 0 : 1, $1.date, $1.name) }
    }
}
