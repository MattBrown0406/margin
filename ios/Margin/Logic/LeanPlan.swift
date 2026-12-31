import Foundation

/// A line the person marked as able to wait, in the order they'd trim them.
struct LeanLine: Equatable, Identifiable {
    var id: UUID
    var name: String
    var planned: Double
    /// Already spent this month (or, for a fund, already put in it): this part of the plan can't be trimmed any more.
    var used: Double
    var order: Int = 0
    /// Everyday lines share one pot: what one of them went over by, the others have less left.
    var isEveryday = false
}

struct LeanSuggestion: Equatable {
    struct Trim: Equatable, Identifiable {
        var id: UUID
        var name: String
        var planned: Double
        /// Taken off the line's monthly amount, in whole dollars where that's enough.
        var trim: Double
        /// What that frees up by the end of the short month.
        var saves: Double
        var newAmount: Double { ((planned - trim) * 100).rounded() / 100 }
    }
    var short: Double
    /// Months the trims apply to, from this one through the short one.
    var months: Int
    var trims: [Trim]
    /// Still short after every line that can wait.
    var stillShort: Double
}

enum LeanPlan {
    /// How much to take off which lines, in the person's order, to cover `short` by the end of a month `monthsAway` from
    /// now (0: this month). Only money not used yet counts as saved this month; later months count in full.
    /// - Parameter everydayLeft: what the everyday lines together have left this month.
    static func suggest(short: Double, monthsAway: Int, lines: [LeanLine], everydayLeft: Double = .infinity) -> LeanSuggestion {
        let later = Double(max(0, monthsAway))
        var need = cents(max(0, short)), shared = cents(max(0, everydayLeft)), trims: [LeanSuggestion.Trim] = []
        for line in lines.sorted(by: { ($0.order, $0.name, $0.id.uuidString) < ($1.order, $1.name, $1.id.uuidString) }) where need > 0 {
            let limit = cents(max(0, line.planned)), free = min(limit, max(0, limit - cents(max(0, line.used))), line.isEveryday ? shared : .infinity)
            // Trimming `t` saves min(t, free) this month and t in each later one.
            let most = later > 0 ? limit : free
            guard most > 0 else { continue }
            func saves(_ t: Double) -> Double { min(t, free) + t * later }
            var trim: Double
            if saves(most) <= need { trim = most }
            else {
                trim = need <= free * (1 + later) ? need / (1 + later) : (need - free) / later
                // Up to a whole dollar: "trim $43", not "trim $42.17".
                trim = min(most, (trim / 100).rounded(.up) * 100)
            }
            need = max(0, need - saves(trim)); if line.isEveryday { shared -= min(trim, free) }
            trims.append(.init(id: line.id, name: line.name, planned: line.planned, trim: trim / 100, saves: saves(trim) / 100))
        }
        return LeanSuggestion(short: max(0, short), months: max(0, monthsAway) + 1, trims: trims, stillShort: need < 0.5 ? 0 : need / 100)
    }
    private static func cents(_ value: Double) -> Double { (value * 100).rounded() }

    /// Whether a trimmed line can go back to its earlier amount: only while it's still at the trimmed one, so an amount the
    /// person has changed since is never overwritten.
    static func canRestore(current: Double, trimmed: Double?, original: Double?) -> Bool {
        guard let trimmed, let original else { return false }
        return abs(current - trimmed) < 0.005 && abs(original - trimmed) >= 0.005
    }
    /// The lean stretch a line was trimmed for has passed.
    static func isOver(until monthKey: String, now: Date, calendar: Calendar = .books) -> Bool { !monthKey.isEmpty && calendar.monthKey(for: now) > monthKey }
}
