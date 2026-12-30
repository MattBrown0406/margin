import Foundation

/// Which synced bank transactions still wait for a decision, and when to look for new ones without being asked.
enum BankReview {
    /// Not imported, not skipped. Pending ones are listed but can't be imported yet, so the badge leaves them out.
    static func awaiting(_ items: [(id: String, pending: Bool)], imported: Set<String>, skipped: Set<String>) -> (all: Int, ready: Int) {
        let waiting = items.filter { !imported.contains($0.id) && !skipped.contains($0.id) }
        return (waiting.count, waiting.filter { !$0.pending }.count)
    }

    /// After a sync that worked. Banks report a few times a day at most.
    static let interval: TimeInterval = 3 * 60 * 60
    /// After one that didn't (offline, service asleep): sooner, but not on every glance at the app.
    static let retryInterval: TimeInterval = 15 * 60

    static func shouldSync(enabled: Bool, signedIn: Bool, lastKnownConnected: Bool?, lastSuccess: Date?, lastAttempt: Date?, now: Date) -> Bool {
        guard enabled, signedIn else { return false }
        // A date in the future (the clock was set back) doesn't hold syncing up.
        func recent(_ date: Date?, within: TimeInterval) -> Bool { date.map { (0..<within).contains(now.timeIntervalSince($0)) } ?? false }
        // With no banks connected, only look once a day in case one was connected on another device.
        return !recent(lastSuccess, within: lastKnownConnected == false ? 24 * 60 * 60 : interval) && !recent(lastAttempt, within: retryInterval)
    }
}
