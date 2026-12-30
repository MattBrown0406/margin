import Foundation

/// The 24-hour pause: something the person wants, parked for a day before deciding.
enum PausePolicy {
    static let wait: TimeInterval = 24 * 60 * 60

    enum Status: String {
        /// Parked; the day may or may not be up.
        case waiting
        /// "Still want it", kept on the list for later.
        case wanted
        /// Bought and recorded as an expense.
        case bought
        /// "Let it go".
        case letGo
    }

    static func readyAt(_ addedAt: Date) -> Date { addedAt.addingTimeInterval(wait) }
    static func isReady(_ addedAt: Date, now: Date) -> Bool { now >= readyAt(addedAt) }

    /// "About 5 hours left", in whole units rounded up so it never says 0 while there's time left.
    static func timeLeft(_ addedAt: Date, now: Date) -> String {
        let seconds = readyAt(addedAt).timeIntervalSince(now)
        guard seconds > 0 else { return "The 24 hours are up" }
        // A clock set back must not promise more than the day itself.
        let minutes = Int((min(seconds, wait) / 60).rounded(.up))
        if minutes < 60 { return "\(minutes) minute\(minutes == 1 ? "" : "s") left" }
        let hours = Int((Double(minutes) / 60).rounded(.up))
        return "About \(hours) hour\(hours == 1 ? "" : "s") left"
    }

    /// What was let go, optionally only since a date.
    static func kept(_ items: [(status: String, amount: Double, decidedAt: Date?)], from start: Date = .distantPast, to end: Date = .distantFuture) -> (count: Int, amount: Double) {
        let gone = items.filter { item in
            guard item.status == Status.letGo.rawValue else { return false }
            guard let day = item.decidedAt else { return start == .distantPast }
            return day >= start && day < end
        }
        return (gone.count, gone.reduce(0) { $0 + max(0, $1.amount) })
    }
}
