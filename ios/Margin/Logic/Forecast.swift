import Foundation

/// A booked intervention that hasn't paid yet.
struct BookedJobInfo: Equatable, Identifiable {
    var id: UUID
    var title: String
    var expectedDate: Date
    var expectedGross: Double
    var expectedNet: Double
    /// Recorded payments (jobIDs) the person said are not this booking.
    var ignoredPaymentIDs: Set<UUID> = []
    /// When the booking was made; payments recorded well before that can't be its payment.
    var bookedAt: Date = .distantPast
    /// The job has paid its Gross and only Net transfers are still expected (its tax set-aside is already decided).
    var grossReceived = false
}

/// One month of the cash-flow calendar: personal Net already received plus Net expected from booked
/// jobs, against the monthly plan.
struct ForecastMonth: Equatable, Identifiable {
    var id: Date { monthStart }
    var monthStart: Date
    var receivedNet: Double
    var expectedNet: Double
    var planned: Double
    var jobs: [BookedJobInfo]
    /// Booked jobs whose expected date has already passed; they are counted in the current month.
    var overdueJobs: [BookedJobInfo]
    /// Running total of `gap` from the current month through this one.
    var cumulative: Double
    /// Late-last-month Net not assigned there, which funds this month (current month only).
    var carriedIn: Double = 0

    /// Net already in the personal account for this month: received in it plus carried in from late last month.
    var inHand: Double { carriedIn + receivedNet }
    var gap: Double { inHand + expectedNet - planned }
    var isShort: Bool { gap < -0.005 }
    /// Short once earlier months' surplus (money already in the personal account) is counted.
    var isRunningShort: Bool { cumulative < -0.005 }
}

/// A paid booking whose Gross is deleted goes back to booked for only the Net still to come. If the Gross is entered
/// again and the transfers already made are linked to it, that Net has to go back on, or it's subtracted twice. The same
/// goes if those transfers are deleted too.
enum BookingNet {
    /// Kept in the booking's ignored payments to tell "its Net was taken off" from "not this one". Never a real job id.
    private static func marker(_ jobID: UUID) -> UUID {
        var bytes = jobID.uuid; bytes.0 ^= 0xFF; bytes.15 ^= 0xFF
        return UUID(uuid: bytes)
    }
    static func gone(expectedNet: Double, ignored: [UUID], jobID: UUID, received: Double) -> (expectedNet: Double, ignored: [UUID]) {
        (expectedNet - received, ignored + [jobID, marker(jobID)].filter { !ignored.contains($0) })
    }
    /// Nil when nothing was taken off for `jobID`. `moreToLink`: other transfers of that job aren't linked again yet.
    static func linked(expectedNet: Double, ignored: [UUID], from jobID: UUID, amount: Double, moreToLink: Bool) -> (expectedNet: Double, ignored: [UUID])? {
        guard ignored.contains(marker(jobID)) else { return nil }
        return (expectedNet + amount, moreToLink ? ignored : ignored.filter { $0 != jobID && $0 != marker(jobID) })
    }
}

enum CashFlowForecast {
    /// An unpaid booking keeps counting (in the current month) for this long after its expected date.
    static let overdueGraceDays = 60

    /// - Parameters:
    ///   - carriedIn: Net from the last days of last month still unassigned; it funds the current month.
    ///   - taxCover: the part of the plan's tax line funded by tax set aside from Gross rather than by Net. A month's
    ///     plan needs that much less Net: the recorded set-asides counted in it (`setAsideByMonth`, by month key) plus
    ///     `setAsideRate` of the Gross still expected from its bookings, capped at `taxLine`.
    static func months(entries: [LedgerEntry], booked: [BookedJobInfo], plannedMonthly: Double, now: Date, count: Int = 6,
                       carriedIn: Double = 0, taxLine: Double = 0, setAsideByMonth: [String: Double] = [:], setAsideRate: Double = 0,
                       calendar: Calendar = .current) -> [ForecastMonth] {
        let current = calendar.startOfMonth(for: now)
        var running = 0.0
        return (0..<max(1, count)).map { offset in
            let start = calendar.date(byAdding: .month, value: offset, to: current) ?? current
            let inMonth = booked.filter { calendar.isSameMonth($0.expectedDate, start) }
            let graceStart = calendar.date(byAdding: .day, value: -overdueGraceDays, to: now) ?? .distantPast
            let overdue = offset == 0 ? booked.filter { $0.expectedDate < current && $0.expectedDate >= graceStart } : []
            let jobs = (overdue + inMonth).sorted { $0.expectedDate < $1.expectedDate }
            let transfers = entries.filter { $0.isNet && calendar.isSameMonth($0.date, start) }
            let endOfToday = calendar.endOfDay(for: now)
            let received = transfers.filter { $0.date < endOfToday }.total
            let scheduled = transfers.filter { $0.date >= endOfToday }.total
            let expectedSetAside = jobs.filter { !$0.grossReceived }.reduce(0) { $0 + max(0, $1.expectedGross) } * min(max(setAsideRate, 0), 1)
            let cover = min(max(0, taxLine), (setAsideByMonth[calendar.monthKey(for: start)] ?? 0) + expectedSetAside)
            let month = ForecastMonth(monthStart: start, receivedNet: received, expectedNet: scheduled + jobs.reduce(0) { $0 + $1.expectedNet },
                                      planned: max(0, plannedMonthly - cover), jobs: jobs, overdueJobs: overdue, cumulative: 0,
                                      carriedIn: offset == 0 ? max(0, carriedIn) : 0)
            running += month.gap
            var result = month; result.cumulative = running
            return result
        }
    }

    /// The first month whose running total goes negative: booked work plus money already received can't cover
    /// the plan. The shortfall is `-cumulative`.
    static func firstShortfall(_ months: [ForecastMonth]) -> ForecastMonth? { months.first(where: \.isRunningShort) }

    /// For each open booking, a recorded payment that is probably it: a Gross with the same title or within 5% of
    /// the expected Gross, or (when the business account isn't tracked) a Net transfer not linked to any recorded
    /// Gross, matched against the expected Net. It must be dated from 30 days before to 60 days after the expected
    /// date and no earlier than 3 days before the booking was made, so a previous job's payment never closes a
    /// new booking. Each payment matches at most one booking; payments linked to a paid booking (`claimed`) or
    /// dismissed for this booking never match.
    static func likelyPayments(for booked: [BookedJobInfo], entries: [LedgerEntry], claimed: Set<UUID>, calendar: Calendar = .current) -> [UUID: LedgerEntry] {
        let normalize: (String) -> String = { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let grossJobIDs = Set(entries.filter(\.isGross).compactMap(\.jobID))
        let close: (Double, Double) -> Bool = { actual, expected in expected > 0 && abs(actual - expected) <= expected * 0.05 }
        // Every plausible (booking, payment) pair…
        var pairs: [(job: BookedJobInfo, entry: LedgerEntry, rank: (Int, Int, Int, TimeInterval))] = []
        for job in booked {
            guard let windowStart = calendar.date(byAdding: .day, value: -30, to: job.expectedDate),
                  // A booking keeps counting for `overdueGraceDays`, so a payment that late must still match it.
                  let to = calendar.date(byAdding: .day, value: max(45, overdueGraceDays), to: job.expectedDate) else { continue }
            let from = max(windowStart, calendar.date(byAdding: .day, value: -3, to: job.bookedAt) ?? .distantPast)
            // Unlinked Nets stand in for the payment only for someone who isn't recording Gross receipts around
            // this time (within 90 days of the booking); otherwise a previous job's own transfer would close the
            // next booking. Those Nets can still be linked by hand in Mark paid.
            let tracksGross = entries.contains { $0.isGross && abs($0.date.timeIntervalSince(job.expectedDate)) <= 90 * 86_400 }
            for entry in entries {
                guard let id = entry.jobID, !claimed.contains(id), !job.ignoredPaymentIDs.contains(id), entry.date >= from, entry.date <= to else { continue }
                let sameTitle = !job.title.isEmpty && normalize(entry.title) == normalize(job.title)
                let plausible = entry.isGross ? (sameTitle || close(entry.amount, job.expectedGross))
                    : entry.isNet && !tracksGross && !grossJobIDs.contains(id) && (sameTitle || close(entry.amount, job.expectedNet))
                // Prefer a Gross receipt, then a matching title, then a matching amount (one client, several bookings),
                // then the closest date.
                let amountMatches = close(entry.amount, entry.isGross ? job.expectedGross : job.expectedNet)
                if plausible { pairs.append((job, entry, (entry.isGross ? 0 : 1, sameTitle ? 0 : 1, amountMatches ? 0 : 1, abs(entry.date.timeIntervalSince(job.expectedDate))))) }
            }
        }
        // …assigned closest-first across all bookings, so a stale unpaid booking can't take a newer job's payment.
        var matches: [UUID: LedgerEntry] = [:], taken = Set<UUID>()
        for pair in pairs.sorted(by: { $0.rank < $1.rank }) {
            guard matches[pair.job.id] == nil, let id = pair.entry.jobID, !taken.contains(id) else { continue }
            matches[pair.job.id] = pair.entry; taken.insert(id)
        }
        return matches
    }

    /// Bookings whose Net should still count as expected income, with `expectedNet` reduced to what's still to come:
    /// - open bookings with no likely recorded payment (full expected Net);
    /// - bookings whose Gross has arrived (matched, or linked when marked paid) whose transfers so far fall short of
    ///   the expected Net — Net is often moved in instalments. An unlinked Net transfer (no recorded Gross of its own)
    ///   dated from the Gross to 30 days after it, within 5% of what's outstanding, counts as that job's transfer.
    ///   Expected Net is only an estimate, so once transfers reach `transferDoneShare` of it the job is done; below
    ///   that the rest stays expected until the person says they're done transferring.
    static let transferDoneShare = 0.75

    /// `alsoClaimed`: payments of bookings already settled, which must never match another booking.
    static func expectedNet(open: [BookedJobInfo], paid: [(booking: BookedJobInfo, jobID: UUID)], entries: [LedgerEntry], alsoClaimed: Set<UUID> = [], calendar: Calendar = .current) -> [BookedJobInfo] {
        let claimed = Set(paid.map(\.jobID)).union(alsoClaimed)
        let matches = likelyPayments(for: open, entries: entries, claimed: claimed, calendar: calendar)
        let grossByJob = Dictionary(entries.filter(\.isGross).compactMap { e in e.jobID.map { ($0, e) } }, uniquingKeysWith: { a, _ in a })
        let usedByMatching = Set(matches.values.compactMap(\.jobID))
        var usedUnlinked = Set<UUID>()
        func outstanding(_ booking: BookedJobInfo, jobID: UUID) -> BookedJobInfo? {
            guard let receipt = grossByJob[jobID] else { return nil }   // paid via a Net (Net-only): nothing more to expect
            let linked = entries.filter { $0.isNet && $0.jobID == jobID }.total
            var remaining = booking.expectedNet - linked
            if remaining > 0.005, let windowEnd = calendar.date(byAdding: .day, value: 30, to: receipt.date),
               let transfer = entries.first(where: { e in
                   guard e.isNet, let id = e.jobID, grossByJob[id] == nil, !claimed.contains(id), !booking.ignoredPaymentIDs.contains(id), !usedByMatching.contains(id), !usedUnlinked.contains(id) else { return false }
                   return e.date >= calendar.startOfDay(for: receipt.date) && e.date <= windowEnd && abs(e.amount - remaining) <= remaining * 0.05
               }), let id = transfer.jobID {
                usedUnlinked.insert(id); remaining -= transfer.amount
            }
            guard remaining > 0.005, booking.expectedNet - remaining < booking.expectedNet * transferDoneShare else { return nil }
            // The rest is expected from when the money actually arrived, so a job that paid late isn't dropped by the
            // overdue grace that only applies to bookings still waiting to pay.
            var result = booking; result.expectedNet = remaining; result.grossReceived = true
            result.expectedDate = max(booking.expectedDate, calendar.startOfDay(for: receipt.date))
            return result
        }
        var result: [BookedJobInfo] = []
        for job in open.sorted(by: { $0.expectedDate < $1.expectedDate }) {
            guard let match = matches[job.id] else { result.append(job); continue }
            if match.isGross, let id = match.jobID, let left = outstanding(job, jobID: id) { result.append(left) }
        }
        for (booking, id) in paid.sorted(by: { $0.booking.expectedDate < $1.booking.expectedDate }) {
            if let left = outstanding(booking, jobID: id) { result.append(left) }
        }
        return result
    }

    /// Open bookings that should still count as expected income: those with no likely recorded payment.
    static func unpaid(_ booked: [BookedJobInfo], entries: [LedgerEntry], claimed: Set<UUID>, calendar: Calendar = .current) -> [BookedJobInfo] {
        let paid = likelyPayments(for: booked, entries: entries, claimed: claimed, calendar: calendar)
        return booked.filter { paid[$0.id] == nil }
    }

    /// Share of Gross that has historically reached the personal account, from the last 12 months of jobs
    /// that recorded at least one transfer. Used to pre-fill a booked job's expected Net.
    static func historicalNetRate(entries: [LedgerEntry], now: Date, calendar: Calendar = .current) -> Double? {
        let cutoff = calendar.date(byAdding: .month, value: -12, to: now) ?? .distantPast
        let jobs = entries.filter { $0.isGross && $0.jobID != nil && $0.date >= cutoff && $0.date < calendar.endOfDay(for: now) }
        var gross = 0.0, net = 0.0
        for job in jobs {
            let transferred = entries.filter { $0.isNet && $0.jobID == job.jobID && $0.date < calendar.endOfDay(for: now) }.total
            guard transferred > 0 else { continue }
            gross += job.amount; net += transferred
        }
        guard gross > 0 else { return nil }
        return min(1, net / gross)
    }
}
