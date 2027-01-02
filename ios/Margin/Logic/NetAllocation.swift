import Foundation

/// A plan line Net can be assigned to this month.
struct AllocationTarget: Equatable {
    enum Kind: String, Equatable { case bill, tax, fund, planned, flexible, extra }
    var name: String
    var kind: Kind
    var monthlyAmount: Double
    var dueDay: Int? = nil
    /// Already assigned to it this month.
    var assigned: Double = 0
    /// Already spent in it this month (a bill that's been paid).
    var spent: Double = 0
    var stillNeeded: Double { max(0, monthlyAmount - assigned) }
}

/// One suggested slice of a Net transfer.
struct AllocationLine: Equatable, Identifiable {
    var id: String { "\(kind.rawValue):\(name)" }
    var name: String
    var kind: AllocationTarget.Kind
    var amount: Double
    var reason: String
}

enum NetAllocator {
    /// The name every flexible line is assigned under, as one pot of everyday money.
    static let flexibleName = "Everyday spending"

    /// This month's targets from the plan: bills (lines with a due day), the tax line, sinking funds, other planned
    /// lines, and flexible lines combined into one everyday pot. `assigned` is what's already assigned this month, by name.
    static func targets(lines: [PlanLine], taxLineName: String, assigned: [String: Double], spent: [String: Double] = [:]) -> [AllocationTarget] {
        var targets: [AllocationTarget] = []
        for line in lines where !line.isFlexible && line.monthlyLimit > 0 {
            let kind: AllocationTarget.Kind = line.name.caseInsensitiveCompare(taxLineName) == .orderedSame ? .tax
                : line.isFund ? .fund : line.dueDay != nil ? .bill : .planned
            targets.append(AllocationTarget(name: line.name, kind: kind, monthlyAmount: line.monthlyLimit, dueDay: line.dueDay, assigned: assigned[line.name] ?? 0, spent: spent[line.name] ?? 0))
        }
        let flexible = lines.filter(\.isFlexible).reduce(0) { $0 + max(0, $1.monthlyLimit) }
        if flexible > 0 { targets.append(AllocationTarget(name: flexibleName, kind: .flexible, monthlyAmount: flexible, assigned: assigned[flexibleName] ?? 0)) }
        return targets
    }

    /// Splits `amount` across what this month's plan still needs, in this order:
    /// 1. bills due by the next expected income (or by month end), earliest first — overdue ones come first;
    /// 2. the tax set-aside; 3. sinking funds; 4. everything else planned, including later bills;
    /// 5. everyday (flexible) money; 6. anything left over goes to `surplusTarget` (a fund), if one is chosen.
    /// What can't be placed stays unassigned (the lines then add up to less than `amount`).
    static func suggest(amount: Double, targets: [AllocationTarget], now: Date, nextIncome: Date?, surplusTarget: String?,
                        calendar: Calendar = .books) -> [AllocationLine] {
        let today = calendar.component(.day, from: now)
        let nextIncomeDay = nextIncome.flatMap { calendar.isSameMonth($0, now) && $0 > now ? calendar.component(.day, from: $0) : nil }
        // A bill due the 31st is due on the last day of a shorter month.
        let monthDays = calendar.range(of: .day, in: .month, for: now)?.count ?? 31
        let due: (AllocationTarget) -> Int = { min($0.dueDay ?? monthDays, monthDays) }
        let cutoff = nextIncomeDay ?? monthDays
        let dueSoon = targets.filter { $0.kind == .bill && due($0) <= cutoff }.sorted { (due($0), $0.name) < (due($1), $1.name) }
        let restOrder: (AllocationTarget) -> Int = { target in target.dueDay == nil ? 99 : due(target) }
        let rest = targets.filter { $0.kind == .planned || ($0.kind == .bill && due($0) > cutoff) }.sorted { (restOrder($0), $0.name) < (restOrder($1), $1.name) }
        let ordered = dueSoon + targets.filter { $0.kind == .tax } + targets.filter { $0.kind == .fund }.sorted { $0.name < $1.name } + rest + targets.filter { $0.kind == .flexible }

        var left = (max(0, amount) * 100).rounded() / 100, lines: [AllocationLine] = []
        for target in ordered where left > 0.005 {
            let slice = min(left, (target.stillNeeded * 100).rounded() / 100)
            guard slice > 0.005 else { continue }
            left = ((left - slice) * 100).rounded() / 100
            var shown = target; shown.dueDay = target.dueDay.map { min($0, monthDays) }
            lines.append(AllocationLine(name: target.name, kind: target.kind, amount: slice, reason: reason(for: shown, today: today, nextIncome: nextIncomeDay.flatMap { due(target) < $0 ? nextIncome : nil }, calendar: calendar)))
        }
        if left > 0.005, let surplus = surplusTarget, !surplus.isEmpty {
            lines.append(AllocationLine(name: surplus, kind: .extra, amount: left, reason: "Everything in the plan is covered; the rest goes to \(surplus)."))
        }
        return lines
    }

    private static func reason(for target: AllocationTarget, today: Int, nextIncome: Date?, calendar: Calendar) -> String {
        switch target.kind {
        case .bill:
            guard let day = target.dueDay else { return "Bill" }
            if target.spent >= target.monthlyAmount - 0.005 { return "Paid this month; this covers it" }
            if day < today { return "Was due the \(day.ordinalString)" }
            if let nextIncome { return "Due the \(day.ordinalString), before your next expected job pays (\(calendar.text(nextIncome, .dateTime.month(.abbreviated).day())))" }
            return "Due the \(day.ordinalString)"
        case .tax: return "This month’s tax set-aside"
        case .fund: return "This month’s contribution"
        case .planned: return "Planned this month"
        case .flexible: return "Everyday spending for the month"
        case .extra: return "Extra"
        }
    }
}

/// One assignment of Net, as `NetCarry` needs it.
struct NetAssigned: Equatable {
    /// "2026-10": the month it was assigned in.
    var month: String
    var target: String
    var kind: String
    var amount: Double
    /// When, if known.
    var date: Date? = nil
}

/// Received Net that's still here at the start of a month, so it can fund that month. A dollar that was spent, assigned,
/// moved to a fund or set aside in an earlier month never comes along, and neither does one that month's plan needed.
enum NetCarry {
    /// Net that arrives this close to the end of a month pays for the next one rather than the one it arrived in.
    static let lateDays = 5

    struct Carry: Codable, Equatable {
        /// Still here and not assigned.
        var money = 0.0
        /// What last month's flexible lines left unspent, as far as recorded spending shows. It isn't in `money`, since not every purchase
        /// may be recorded and it's offered for a fund, but it can pay for this month's first days (`FlexibleFunding`).
        var unspent = 0.0
        /// This month's bills already paid in the last days of the month before, by category: the money is gone, but this
        /// month's plan no longer needs it.
        var paidAhead: [String: Double] = [:]
        /// What each fund, and the tax reserve, can still pay for by itself, by line name. (The reserve is below zero when this
        /// month's tax payments wait for what's put in it this month.)
        var held: [String: Double] = [:]
        /// How much of what the plan puts in each fund from now on `held` may include already.
        var counted: [String: Double] = [:]
        /// The part of `held` that's only the plan's amount, not known to have been moved: the first to go if more is spent than was here.
        var unmoved: [String: Double] = [:]
        /// What purchases took of the rest of `held`, for a fund nobody typed a balance for since: its balance still shows that, so a refund of it isn't new.
        var stillShown: [String: Double] = [:]
        /// The part of `held` that was assigned in these months, or refunded. Assigning moves no money, so it goes too if it was spent on something else.
        var assigned: [String: Double] = [:]
        /// The part of `money` that was in a fund until the plan was edited this month.
        var freed = 0.0
        /// Spending over the plan in these months that hasn't been refunded, by line, and how much of all of it this money paid for.
        /// (Anything more was paid some other way.) That's what a refund can give back.
        var over: [String: Double] = [:]
        var paidOver = 0.0
        /// How much of the bills' and everyday lines' spending within the plan this money paid for, less what was refunded.
        var paidWithin = 0.0
        /// For a fund whose balance was typed after a purchase this month: what it paid, or still can, toward this month's purchases.
        var paysThisMonth: [String: Double] = [:]
        /// The part of `held` that came back this month, for earlier months' purchases, and that the fund's balance doesn't show.
        var refunded: [String: Double] = [:]
        /// What each pot has for this month's purchases (`Affordability.spokenFor`).
        var canPay: [String: Double] { held.merging(paysThisMonth) { $1 } }
        var paidAheadTotal: Double { paidAhead.values.reduce(0, +) }
    }

    /// Worked forward a month at a time from the first Net (at most ten years back): money that's still here doesn't stop being
    /// here because it came long ago. In each finished month:
    /// - Net that arrived before the last days, and what was carried in, pays for that month's plan first (whether or not
    ///   every purchase was recorded), then for spending over the plan and money saved beyond it. Only the rest carries on.
    ///   That's the same arithmetic the forecast does, so its numbers don't jump on the 1st. What the plan left unspent isn't
    ///   carried: `leftover` offers it for a fund.
    /// - Late Net isn't needed by that month's plan. It carries on less what it paid for: money saved or promised, and spending
    ///   from the day it arrived, that the earlier money didn't cover.
    /// - A purchase from a fund, or a tax payment, comes out of what was saved for it; only the rest comes out of Net. What the plan
    ///   puts in a fund has left Net whether or not it was assigned, so the fund can pay with it.
    /// - A refund of an earlier month's purchase gives back what that purchase took beyond the plan (this month's included).
    ///
    /// Carried money and funds together shouldn't be more than the cash that's really there, whatever a fund's own balance says:
    /// that can be out of date or edited by hand, and can already include the plan's monthly amount.
    /// - Parameters:
    ///   - setAside: tax set aside from Gross that was received, by month key; it paid for that much of the tax line.
    ///   - balances: what each fund says it holds now, and everything ever put in the tax reserve, by line name. What was recorded as
    ///     put in during these months is taken back off. The rest may have been there before them, or be the plan's own monthly
    ///     amount added by hand, so it's never counted on top of that.
    ///   - balancesAt: when a fund's balance was last typed, if known: it already reflects purchases before that moment, and none since.
    ///     Unknown, it's taken as never lowered for a purchase.
    ///   - fundPaid: by fund and month key, how much of its purchases a balance typed afterwards came down for: the fund paid that, and
    ///     Net the rest.
    ///   - moved: money put in a fund that didn't come from that month's Net (last month's leftover).
    ///   - taxPaid: estimated tax payments, and how much of each came out of the tax reserve. The rest of one that used the reserve
    ///     came out of Net (`beyondReserve`).
    ///   - lines: today's plan. Each finished month goes by the plan it had (`PlanLine.past`), with the lines `removed` since.
    ///   - checkpoints: what months came to before the plan was edited (`Checkpoint`). ended: what became of a pot that's gone since.
    static func carry(nets: [(date: Date, amount: Double)], entries: [LedgerEntry], lines: [PlanLine], removed: [PlanLine] = [], assigned: [NetAssigned], taxLineName: String,
                      setAside: [String: Double] = [:], balances: [String: Double] = [:], balancesAt: [String: Date] = [:], fundPaid: [String: [String: Double]] = [:], moved: [NetAssigned] = [], taxPaid: [(date: Date, amount: Double, fromReserve: Double)] = [],
                      checkpoints: [Checkpoint] = [], ended: (String) -> PotEnd = { _ in .free }, now: Date, calendar: Calendar = .books) -> Carry {
        let records = Records(nets: nets, entries: entries, lines: lines, removed: removed, assigned: assigned, taxLineName: taxLineName, setAside: setAside, balances: balances, balancesAt: balancesAt, fundPaid: fundPaid, moved: moved, taxPaid: taxPaid)
        return carry(records, checkpoints: checkpoints, ended: ended, now: now, calendar: calendar)
    }
    static func carry(_ records: Records, checkpoints: [Checkpoint], ended: (String) -> PotEnd, now: Date, calendar: Calendar = .books) -> Carry {
        follow(records, from: latest(checkpoints, records, ended, now, calendar), ended: ended, now: now, calendar: calendar).carry
    }
    /// - Returns: `start`: how the month began (`Checkpoint.state`). carry: the same, with what has come back to earlier months since.
    static func follow(_ records: Records, from begin: (point: Checkpoint, state: State)? = nil, ended: (String) -> PotEnd, now: Date, calendar: Calendar = .books) -> (start: State, carry: Carry) {
        let nets = records.nets, lines = records.lines, removed = records.removed, assigned = records.assigned, taxLineName = records.taxLineName, setAside = records.setAside
        let balances = records.balances, balancesAt = records.balancesAt, fundPaid = records.fundPaid, moved = records.moved, taxPaid = records.taxPaid
        let entries = records.entries.matchingRefunds(calendar: calendar)
        let thisMonth = calendar.startOfMonth(for: now), today = calendar.endOfDay(for: now), opened = records.opening.flatMap { $0.start < today ? $0 : nil }, first = opened?.start ?? nets.map(\.date).min() ?? now
        guard let earliest = calendar.date(byAdding: .month, value: -120, to: thisMonth) else { return (State(), Carry()) }
        let isTax: (String) -> Bool = { $0.caseInsensitiveCompare(taxLineName) == .orderedSame }
        let toTax = AllocationTarget.Kind.tax.rawValue, toFund = AllocationTarget.Kind.fund.rawValue, extra = AllocationTarget.Kind.extra.rawValue
        let saves: Set<String> = [toFund, toTax, extra]
        let assignedByMonth = Dictionary(grouping: assigned, by: \.month)
        func monthPlan(_ month: String) -> [PlanLine] {
            lines.planned(in: month, removed: removed).map { line in
                // A fund then that's a bill or everyday line now has no pot to follow.
                var line = line; if line.isFund, !lines.contains(where: { $0.name == line.name && $0.isFund }) { line.isFund = false }
                return line
            }
        }
        /// Everyday lines, now or then.
        let everyday = Set((lines + removed).filter { line in line.isFlexible || line.past.contains { $0.isFlexible } }.map(\.name))
        var month = min(thisMonth, begin.flatMap { calendar.startOfMonth(key: $0.point.month) } ?? max(calendar.startOfMonth(for: first), earliest)), carry = Carry()
        // Sorted, so each month below reads only its own.
        let purchases = (entries + beyondReserve(taxPaid, entries: entries, lines: lines, taxLineName: taxLineName)).filter { $0.isPersonalExpense && $0.date < today && $0.date >= month.addingTimeInterval(-40 * 86_400) }.sorted { $0.date < $1.date }

        // Lines with a pot of their own now.
        let pots = lines.filter { $0.isFund || isTax($0.name) }, potNames = Set(pots.map(\.name)), firstKey = calendar.monthKey(for: month)
        func given(_ list: [NetAssigned], to pot: PlanLine) -> (planned: Double, extra: Double) {
            (list.filter { isTax(pot.name) ? $0.kind == toTax : $0.kind == toFund && $0.target == pot.name }.reduce(0) { $0 + $1.amount },
             list.filter { $0.kind == extra && $0.target == pot.name }.reduce(0) { $0 + $1.amount })
        }
        // Tax payments recorded only in the tax planner. One that's also an expense on the tax line is counted there.
        var taxOut: [String: Double] = [:], expenses = entries.filter { $0.isPersonalExpense && isTax($0.category) && $0.date < today }
        var paidBefore = max(0, expenses.filter { $0.date < month }.total)
        for payment in taxPaid where payment.date < today {
            if let twin = expenses.firstIndex(where: { isTwin($0, payment) }) { expenses.remove(at: twin) }
            else if payment.date < month { paidBefore += payment.fromReserve }
            else { taxOut[calendar.monthKey(for: payment.date), default: 0] += payment.fromReserve }
        }
        /// Put in a pot from elsewhere than the month's Net, less tax payments that aren't among the entries.
        func elsewhere(_ pot: PlanLine, _ key: String) -> Double {
            moved.filter { $0.month == key && $0.target == pot.name }.reduce(0) { $0 + $1.amount } + (isTax(pot.name) ? max(0, setAside[key] ?? 0) - (taxOut[key] ?? 0) : 0)
        }
        let potPurchases = Dictionary(grouping: entries.filter { $0.isPersonalExpense && $0.date < today && potNames.contains($0.category) }, by: \.category)
        func outOf(_ pot: PlanLine, _ which: (LedgerEntry) -> Bool) -> Double { (potPurchases[pot.name] ?? []).filter(which).total }
        func reflected(_ entry: LedgerEntry) -> Bool { balancesAt[entry.category].map { entry.date < $0 } ?? false }
        /// What the fund paid during these months for purchases its balance reflects. (No more than was recorded: a balance also comes down
        /// for other reasons.)
        func paidBack(_ pot: PlanLine, only month: String? = nil) -> Double {
            (fundPaid[pot.name] ?? [:]).filter { month == nil ? $0.key >= firstKey : $0.key == month }.reduce(0) { sum, paid in
                sum + min(paid.value, outOf(pot) { $0.amount > 0 && reflected($0) && calendar.monthKey(for: $0.date) == paid.key })
            }
        }
        var kept = Set<String>(), account = 0.0, inPots = 0.0, byHandLeft: [String: Double] = [:]
        // The part of each pot that was Net received here, and what each paid for.
        var fromNet: [String: Double] = [:], potPaid: [String: Double] = [:]
        func rolled(_ pot: PlanLine, _ key: String) -> Double { moved.filter { $0.month == key && $0.target == pot.name }.reduce(0) { $0 + $1.amount } }
        let ownNow = records.own(since: firstKey)
        var opening: [String: Double] = [:], typedAt: [String: Date] = [:], gone: [String: String] = [:]
        if let begin {
            var state = begin.state; opening = begin.point.own; typedAt = begin.point.typedAt
            // The reserve is the tax line's, whichever that is. A pot that's gone without this having been worked out again went on another device.
            func hand(_ name: String, to pot: String) {
                if let mine = opening.removeValue(forKey: name) { opening[pot, default: 0] += mine }
                if let at = typedAt.removeValue(forKey: name), typedAt[pot] == nil { typedAt[pot] = at }
            }
            if let tax = pots.first(where: { isTax($0.name) })?.name, state.taxLine != tax, state.carry.held[state.taxLine] != nil { hand(state.taxLine, to: tax); state.end(state.taxLine, .pot(tax)) }
            for name in state.carry.held.keys.sorted() where !potNames.contains(name) {
                let end = name == state.taxLine ? .kept : ended(name)
                if case .pot(let other) = end, potNames.contains(other) { hand(name, to: other); state.end(name, end) } else if case .kept = end { state.end(name, end, in: firstKey) } else { state.end(name, .free, in: firstKey) }
            }
            carry = state.carry; gone = state.gone
            let bills = Dictionary(monthPlan(firstKey).filter { !$0.isFlexible && !$0.isFund }.map { ($0.name, $0.monthlyLimit) }, uniquingKeysWith: +)
            carry.paidAhead = carry.paidAhead.reduce(into: [:]) { if let limit = bills[$1.key], limit > 0.005 { $0[$1.key] = min(limit, $1.value) } }
            account = state.account; inPots = state.inPots; byHandLeft = state.byHandLeft; kept = Set(state.kept); fromNet = state.fromNet; potPaid = state.potPaid
            var past = records; past.assigned = assigned.filter { $0.month < firstKey }; past.moved = moved.filter { $0.month < firstKey }; past.setAside = setAside.filter { $0.key < firstKey }
            for pot in pots {
                // What its balance was raised by since, other than by Net. A new pot has all it says it has.
                let change = (ownNow[pot.name] ?? 0) - (opening[pot.name] ?? -past.recorded(pot.name)), there = isTax(pot.name) ? change : max(0, change), more = elsewhere(pot, firstKey)
                // As far as the plan had put money in it already, a higher balance only shows that. It's in the pot now, not in the account.
                let shown = isTax(pot.name) ? 0 : min(there, max(0, carry.unmoved[pot.name] ?? 0)), from = min(shown, max(0, account))
                if shown > 0 { carry.unmoved[pot.name, default: 0] -= shown; account -= from }
                carry.held[pot.name, default: 0] += there - shown + more; inPots += there - shown + from + more; fromNet[pot.name, default: 0] += rolled(pot, firstKey)
                if there > 0.005 { carry.counted[pot.name, default: 0] += there; byHandLeft[pot.name, default: 0] += there - shown; kept.insert(pot.name) }
            }
        } else {
        for pot in pots {
            let recent = given(assigned.filter { $0.month >= firstKey }, to: pot), other = moved.filter { $0.month >= firstKey && $0.target == pot.name }.reduce(0) { $0 + $1.amount }
            let fromGross = isTax(pot.name) ? setAside.filter { $0.key >= firstKey }.values.reduce(0, +) + paidBefore : 0
            let spentBefore = isTax(pot.name) ? 0 : outOf(pot) { $0.date < month && !reflected($0) } - paidBack(pot)
            var there = max(0, (balances[pot.name] ?? 0) - recent.planned - recent.extra - other - fromGross - spentBefore)
            // A typed balance is followed month by month below, never under zero. Here as well, or what a fund couldn't pay for before the
            // starting money was counted would come out of that.
            if opened != nil, !isTax(pot.name), let at = balancesAt[pot.name], at < month {
                let added = (assigned.filter { $0.kind == extra || $0.kind == toFund } + moved).filter { $0.target == pot.name && $0.month < firstKey && ($0.date ?? .distantPast) >= at }
                let changes = added.map { (date: calendar.startOfDay(for: $0.date ?? at), amount: $0.amount, turn: 0) }
                    + (potPurchases[pot.name] ?? []).filter { $0.date < month && !reflected($0) }.map { (date: $0.date, amount: -$0.amount, turn: 1) }
                let typed = max(0, (balances[pot.name] ?? 0) - recent.planned - recent.extra - other - added.reduce(0) { $0 + $1.amount })
                there = max(there, changes.sorted { (calendar.startOfMonth(for: $0.date), $0.turn, $0.date) < (calendar.startOfMonth(for: $1.date), $1.turn, $1.date) }.reduce(typed) { max(0, $0 + $1.amount) })
            }
            // What was recorded as put in before the money there was counted isn't the person's own count: the plan's amounts come on top.
            var past = records; past.assigned = assigned.filter { $0.month < firstKey }; past.moved = moved.filter { $0.month < firstKey }; past.setAside = setAside.filter { $0.key < firstKey }
            carry.held[pot.name] = there + elsewhere(pot, firstKey); carry.counted[pot.name] = max(0, there - (opened == nil ? 0 : past.recorded(pot.name)))
        }
            kept = Set(carry.counted.filter { $0.value > 0.005 }.keys)      // balances the person keeps up themselves
            // The money itself, as an upper limit: what's in the account, and what's in the pots. Purchases it couldn't cover were paid some
            // other way. A balance kept up by hand may include plan amounts that left the account (`byHandLeft`).
            inPots = carry.held.values.reduce(0, +); byHandLeft = carry.counted
            for pot in pots { fromNet[pot.name] = rolled(pot, firstKey) }
            if let opened {
                carry.money = opened.amount; account = opened.amount
                // Purchases from before it were paid for, so a refund of one is money that came in since.
                carry.paidWithin = max(0, entries.filter { $0.isPersonalExpense && $0.date < opened.start && !potNames.contains($0.category) }.total)
            }
        }
        /// A refund goes back to what paid: the pot, if its line was one when the purchase was made, and the purchase was its own.
        func paidByPot(_ refund: LedgerEntry) -> Bool {
            guard let pot = pots.first(where: { $0.name == refund.category }), let bought = refund.refundOf, !isTax(pot.name) else { return potNames.contains(refund.category) }
            func isIt(_ entry: LedgerEntry) -> Bool { entry.date == bought && entry.amount > 0 && abs(entry.amount - (refund.refundOfAmount ?? entry.amount)) < 0.005 }
            if let end = gone[pot.name], calendar.monthKey(for: bought) < end { return false }
            let month = calendar.monthKey(for: bought), itself = (potPurchases[pot.name] ?? []).contains(where: isIt)
            // A fund that was merged into this one since paid for it, if not this one.
            return itself ? pot.planned(in: month).isFund : removed.contains { gone in
                gone.planned(in: month).isFund && entries.contains { $0.category == gone.name && $0.isPersonalExpense && isIt($0) }
            }
        }
        /// What each fund paid for since its balance was typed. A refund of that is the fund's, whatever its line went over by before.
        var paidSinceTyped: [String: Double] = [:]
        /// What refunds of earlier months' purchases put back: in this money, and in the pots that paid. Money only as far as this money paid
        /// for them.
        /// - Returns: also how much of each line's spending over the plan they undo.
        func refund(_ returned: [LedgerEntry], _ key: String) -> (undone: [String: Double], within: Double, back: Double, toPots: [String: Double]) {
            var undone: [String: Double] = [:], within = 0.0, toPots: [String: Double] = [:]
            for (name, amount) in Dictionary(returned.filter(paidByPot).map { ($0.category, -$0.amount) }, uniquingKeysWith: +) {
                // What a typed balance already went up by is back in the fund.
                let over = min(max(0, amount + min(0, fundPaid[name]?[key] ?? 0) - (paidSinceTyped[name] ?? 0)), carry.over[name] ?? 0)
                undone[name] = over; toPots[name] = amount - over
            }
            for (name, amount) in Dictionary(returned.filter { !paidByPot($0) }.map { (carry.over[$0.category] == nil && everyday.contains($0.category) ? NetAllocator.flexibleName : $0.category, -$0.amount) }, uniquingKeysWith: +) {
                let over = min(amount, max(0, (carry.over[name] ?? 0) - (undone[name] ?? 0)))
                undone[name, default: 0] += over; within += amount - over
            }
            within = min(within, carry.paidWithin)
            return (undone, within, min(carry.paidOver, undone.values.reduce(0, +)) + within, toPots)
        }

        var index = purchases.startIndex
        // The first month's own bills may have been paid just before it.
        if begin == nil { for line in monthPlan(firstKey) where !line.isFlexible && !line.isFund && !isTax(line.name) {
            guard let due = line.dueDay else { continue }
            let early = min(line.monthlyLimit, BillPayments.early(line.name, dueDay: due, planned: line.monthlyLimit, in: month, entries: purchases.filter { $0.date < thisMonth }, now: now, calendar: calendar))
            if early > 0.005 { carry.paidAhead[line.name] = early }
        } }
        while month < thisMonth, let next = calendar.date(byAdding: .month, value: 1, to: month),
              let lateStart = calendar.date(byAdding: .day, value: -lateDays, to: next) {
            while index < purchases.endIndex, purchases[index].date < month { index += 1 }
            var after = index
            while after < purchases.endIndex, purchases[after].date < next { after += 1 }
            let all = Array(purchases[index..<after]), mine = all.filter { !$0.undoesPurchase(before: month) }; index = after
            let key = calendar.monthKey(for: month), nextKey = calendar.monthKey(for: next), lines = monthPlan(key), received = nets.filter { $0.date >= month && $0.date < next }
            let plan = lines.reduce(0) { $0 + $1.monthlyLimit }, taxLine = lines.filter { isTax($0.name) }.reduce(0) { $0 + $1.monthlyLimit }
            let flexible = Set(lines.filter(\.isFlexible).map(\.name))
            func line(_ category: String) -> String { flexible.contains(category) ? NetAllocator.flexibleName : category }
            /// What this month's plan put in each pot. One that was a bill or everyday line then got nothing.
            let intoPot = Dictionary(lines.filter { potNames.contains($0.name) && ($0.isFund || isTax($0.name)) }.map { ($0.name, $0.monthlyLimit) }, uniquingKeysWith: +)
            let pots = pots.map { pot in var pot = pot; pot.monthlyLimit = intoPot[pot.name] ?? 0; return pot }
            let returned = refund(all.filter { $0.undoesPurchase(before: month) }, key)
            for (name, amount) in returned.toPots { carry.held[name, default: 0] += amount; fromNet[name, default: 0] += min(amount, potPaid[name] ?? 0); potPaid[name, default: 0] -= min(amount, potPaid[name] ?? 0)
                if balancesAt[name] == nil { let shown = min(amount, carry.stillShown[name] ?? 0); carry.stillShown[name, default: 0] -= shown; carry.unmoved[name, default: 0] += amount - shown; carry.assigned[name, default: 0] += shown }
            }
            let lateNets = received.filter { $0.date >= lateStart }, late = lateNets.reduce(0) { $0 + $1.amount }
            let before = carry.money + returned.back + received.filter { $0.date < lateStart }.reduce(0) { $0 + $1.amount }
            let assignments = assignedByMonth[key] ?? [], allGiven = assignments.reduce(0) { $0 + $1.amount }
            let taxFromGross = min(max(0, taxLine), setAside[key] ?? 0)
            let spokenFor = Affordability.spokenFor(entries: mine, lines: lines, next: monthPlan(nextKey), assigned: assignments.map { ($0.target, $0.kind, $0.amount) }, taxLineName: taxLineName, taxFromGross: taxFromGross,
                                                    held: carry.held, counted: carry.counted, paidAhead: carry.paidAhead, now: next.addingTimeInterval(-1), calendar: calendar)
            // What really went out or was promised. Paying for something it was assigned to counts once, and a repair or a tax
            // payment comes out of its pot (what was in it, and what this month's Net put in) before anything else.
            var pot = Dictionary(pots.map { line in let put = given(assignments, to: line); return (line.name, (carry.held[line.name] ?? 0) + put.planned + put.extra) }, uniquingKeysWith: { a, _ in a })
            var past: [String: Double] = [:]
            let spending = mine.compactMap { entry -> LedgerEntry? in
                guard let there = pot[entry.category] else { return entry }
                // A refund first undoes what the pot couldn't pay for.
                let fromNet = entry.amount >= 0 ? max(0, entry.amount - max(0, there)) : max(entry.amount, -(past[entry.category] ?? 0))
                past[entry.category, default: 0] += fromNet; pot[entry.category] = there - (entry.amount - fromNet)
                guard abs(fromNet) > 0.005 else { return nil }
                var rest = entry; rest.amount = fromNet; return rest
            }
            let spent = Dictionary(spending.map { (line($0.category), $0.amount) }, uniquingKeysWith: +)
            let promised = Dictionary(assignments.filter { !saves.contains($0.kind) }.map { ($0.target, $0.amount) }, uniquingKeysWith: +)
            let saved = assignments.filter { saves.contains($0.kind) }.reduce(0) { $0 + $1.amount }, used = Set(spent.keys).union(promised.keys)
            // Perhaps put in funds by hand, which only their balance shows.
            let byHand = pots.reduce(0) { $0 + (kept.contains($1.name) ? max(0, $1.monthlyLimit - (isTax($1.name) ? taxFromGross : 0) - given(assignments, to: $1).planned) : 0) }
            let arrived = lateNets.map(\.date).min().map(calendar.startOfDay(for:)) ?? next
            let sinceArrival = Dictionary(spending.filter { $0.date >= arrived }.map { (line($0.category), $0.amount) }, uniquingKeysWith: +)
            /// What was assigned to a line, less what of it paid for `over`.
            func promisedTo(_ name: String, without over: [String: Double]) -> Double {
                let given = promised[name] ?? 0, planned = name == NetAllocator.flexibleName ? lines.filter(\.isFlexible).reduce(0) { $0 + $1.monthlyLimit } : lines.filter { $0.name == name && !$0.isFund }.reduce(0) { $0 + $1.monthlyLimit } - (carry.paidAhead[name] ?? 0)
                return given - min(over[name] ?? 0, max(0, given - max(0, planned)))
            }
            /// What this month passes on, had `over` not been spent.
            func passedOn(without over: [String: Double]) -> Double {
                let went = used.reduce(0) { $0 + max(0, (spent[$1] ?? 0) - (over[$1] ?? 0), promisedTo($1, without: over)) } + saved
                // Past the plan and whatever went beyond it, and past what really went out if that's more.
                let surplus = max(0, before - max(went, max(0, plan - taxFromGross - carry.paidAheadTotal) + spokenFor.now - over.values.reduce(0, +)))
                // What was left of the earlier money when the late pay arrived (spending past zero was paid some other way), and what
                // was spent, saved or still promised from then on.
                let leftBefore = max(0, before - byHand - max(0, spending.filter { $0.date < arrived }.total))
                let since = max(0, sinceArrival.reduce(0) { $0 + $1.value - min(over[$1.key] ?? 0, max(0, $1.value)) }) + saved + used.reduce(0) { $0 + max(0, (promised[$1] ?? 0) - max(0, spent[$1] ?? 0)) }
                let lateLeft = min(late, max(0, leftBefore + late - since))
                // Never more than what's unassigned, however the month went.
                return min(surplus + lateLeft, max(0, before + late - allGiven + promised.keys.reduce(0) { $0 + (promised[$1] ?? 0) - promisedTo($1, without: over) }))
            }
            var left = passedOn(without: [:]); let overTotal = spokenFor.over.values.reduce(0, +)
            // Only what the flexible lines left: a bill or a fund with nothing recorded was most likely still paid.
            // Assigning money to them doesn't spend it.
            // (What they were assigned past their plan and didn't spend is still here too: it was one pot for whatever came up.)
            let everydayPlan = max(lines.filter(\.isFlexible).reduce(0) { $0 + $1.monthlyLimit }, promised[NetAllocator.flexibleName] ?? 0), everydaySpent = max(0, spent[NetAllocator.flexibleName] ?? 0), everyday = everydayPlan - everydaySpent
            let onlyPromised = max(0, min(everydayPlan, promised[NetAllocator.flexibleName] ?? 0) - everydaySpent)
            func went(without over: [String: Double]) -> Double { used.reduce(0) { $0 + max(0, (spent[$1] ?? 0) - (over[$1] ?? 0), promisedTo($1, without: over)) } + saved }
            // A pot keeps what the plan put in it, if the month's money reached that far and wasn't spent on something else.
            let reached = before + 0.005 >= plan - taxFromGross - carry.paidAheadTotal
            var held: [String: Double] = [:], counted = carry.counted, unmoved = carry.unmoved, stillShown = carry.stillShown, inPot = carry.assigned
            /// What goes in each pot from the plan (`known` may be in its balance already), and what's left for everything else (with what was only
            /// assigned to everyday lines), had `over` not been spent.
            func share(_ left: Double, without over: [String: Double]) -> (known: [String: Double], new: [String: Double], rest: Double) {
                let here = before + late - went(without: over) - left; var stayed = max(0, here), known: [String: Double] = [:], new: [String: Double] = [:]
                for line in pots {
                    let fromPlan = max(0, line.monthlyLimit - (isTax(line.name) ? taxFromGross : 0) - given(assignments, to: line).planned)
                    // A balance the person keeps up may have had it put in by hand, however little arrived. Otherwise it's there only if it
                    // wasn't spent; what this month's money spent on the line itself is it.
                    let before = min(fromPlan, carry.counted[line.name] ?? 0, stayed), own = max(0, (spent[line.name] ?? 0) - (over[line.name] ?? 0))
                    let more = reached ? min(fromPlan - before, max(0, stayed - before) + own) : 0
                    known[line.name] = before; new[line.name] = more; stayed = max(0, stayed - (kept.contains(line.name) ? fromPlan : max(0, more - own)))
                }
                return (known, new, stayed + max(0, onlyPromised + min(0, here)))
            }
            let shared = share(left, without: [:]), stayed = shared.rest
            // What spending over the plan took: from what would have carried on, from the pots, and from what the everyday lines left.
            var paidOver = 0.0
            if overTotal > 0 {
                let kept = passedOn(without: spokenFor.over), instead = share(kept, without: spokenFor.over)
                let fromPots = pots.reduce(0) { $0 + max(0, (instead.new[$1.name] ?? 0) - (shared.new[$1.name] ?? 0)) }
                paidOver = min(overTotal, max(0, kept - left) + fromPots + max(0, max(0, min(instead.rest, everyday)) - max(0, min(stayed, everyday))))
            }
            for line in pots {
                let put = given(assignments, to: line), new = shared.new[line.name] ?? 0
                counted[line.name, default: 0] -= shared.known[line.name] ?? 0
                let bought = mine.filter { $0.category == line.name }
                let after = max(0, (carry.held[line.name] ?? 0) + put.planned + new + put.extra - bought.total); var cameBack = 0.0
                if balancesAt[line.name] == nil {
                    // Purchases came first out of what its balance shows, and refunds go back there.
                    var shown = max(0, (carry.held[line.name] ?? 0) - (unmoved[line.name] ?? 0)) + put.planned + put.extra
                    let took = min(shown, bought.filter { $0.amount > 0 }.total); stillShown[line.name, default: 0] += took
                    let back = min(-bought.filter { $0.amount < 0 }.total, stillShown[line.name] ?? 0); stillShown[line.name, default: 0] -= back
                    shown += back - took; cameBack = back; unmoved[line.name] = max(0, after - shown)
                } else { unmoved[line.name] = min(after, (unmoved[line.name] ?? 0) + new); stillShown[line.name] = 0 }
                held[line.name] = after
                inPot[line.name] = min(after - (unmoved[line.name] ?? 0), (inPot[line.name] ?? 0) + put.planned + put.extra + cameBack)      // a refund is in the account, too
                // A refund of nothing that's recorded is money that came in, too.
                let mostHere = (fromNet[line.name] ?? 0) + put.planned + put.extra + new + (shared.known[line.name] ?? 0) + max(0, -bought.total)
                fromNet[line.name] = min(after, mostHere); potPaid[line.name, default: 0] += min(max(0, bought.total), max(0, mostHere - after))
            }
            var unspent = max(0, min(stayed, everyday))
            // Follow the account through the month, then never count more than is there.
            var took: [String: Double] = [:]       // by purchases from pots that were empty
            var movable = carry.assigned.values.reduce(0, +)       // in the pots, but only assigned there: still in the account really
            inPots += taxOut[key] ?? 0       // taken off with the month's other tax money above; a payment can't make the pots look empty before it
            for (_, amount, pot) in (received.map { ($0.date, $0.amount, String?.none) } + all.map { ($0.date, -$0.amount, potNames.contains($0.category) ? $0.category : nil) }).sorted(by: { ($0.0, $1.1) < ($1.0, $0.1) }) {
                let fromPot = pot != nil ? min(max(0, inPots), max(0, -amount)) : 0
                inPots -= fromPot; if let pot, amount < 0 { took[pot, default: 0] += -amount - fromPot }
                let short = max(0, -(account + amount + fromPot)), lent = pot == nil ? min(short, max(0, movable), max(0, inPots)) : 0
                inPots -= lent; movable -= lent
                account = max(0, account + amount + fromPot)
            }
            inPots -= taxOut[key] ?? 0
            /// Money that left the account, or a pot if the account was empty.
            func gone(_ amount: Double) { let rest = max(0, amount - account); account = max(0, account - amount); inPots -= rest }
            let perPot = pots.map { line in let put = given(assignments, to: line); return (name: line.name, amount: put.planned + put.extra) }, toPots = perPot.reduce(0) { $0 + $1.amount }
            let movedIn = min(account, perPot.reduce(0) { $0 + max(0, $1.amount - (took[$1.name] ?? 0)) })      // the rest already paid for purchases from them
            account -= movedIn; inPots += movedIn
            gone(max(0, saved - toPots)); gone(moved.filter { $0.month == key }.reduce(0) { $0 + $1.amount })
            for line in pots {
                let amount = min(byHandLeft[line.name] ?? 0, max(0, line.monthlyLimit - (isTax(line.name) ? taxFromGross : 0) - given(assignments, to: line).planned))
                byHandLeft[line.name, default: 0] -= amount; gone(amount)
            }
            if inPots < 0 { account = max(0, account + inPots); inPots = 0 }
            let counting = left + unspent + held.values.reduce(0, +)
            var excess = max(0, left + unspent + held.values.reduce(0, +) - account - inPots)
            for line in pots where excess > 0 {
                let gone = min(excess, unmoved[line.name] ?? 0)
                unmoved[line.name, default: 0] -= gone; held[line.name, default: 0] -= gone; excess -= gone
            }
            let fewer = min(excess, unspent); unspent -= fewer; excess -= fewer
            let less = min(excess, left); left -= less; excess -= less
            for line in pots where excess > 0 {
                let gone = min(excess, max(0, inPot[line.name] ?? 0))
                inPot[line.name, default: 0] -= gone; held[line.name, default: 0] -= gone; excess -= gone
            }
            // That was taken by spending over the plan: this month's, or an earlier month's that only shows now (Net had been assigned).
            let trimmed = max(0, counting - left - unspent - held.values.reduce(0, +))
            // The rest went on this month's plan, whether or not every purchase was recorded: it isn't there for next month's.
            account = min(account, max(0, left + unspent + held.values.reduce(0, +) - inPots))
            for line in pots {
                let more = elsewhere(line, nextKey); fromNet[line.name] = min(fromNet[line.name] ?? 0, held[line.name] ?? 0) + rolled(line, nextKey)
                held[line.name, default: 0] += more; inPots += more
            }
            var over = carry.over.merging(spokenFor.over, uniquingKeysWith: +)
            for (name, amount) in returned.undone { over[name, default: 0] -= amount }
            carry = Carry(money: (left * 100).rounded() / 100, unspent: (unspent * 100).rounded() / 100, paidAhead: spokenFor.paidAhead, held: held, counted: counted, unmoved: unmoved, stillShown: stillShown, assigned: inPot,
                          over: over.filter { $0.value > 0.005 }, paidOver: min(over.values.reduce(0) { $0 + max(0, $1) }, max(0, carry.paidOver - returned.back + returned.within) + paidOver + trimmed),
                          paidWithin: max(0, carry.paidWithin - returned.within) + min(before + late, spent.reduce(0) { potNames.contains($1.key) ? $0 : $0 + max(0, $1.value - (spokenFor.over[$1.key] ?? 0)) }))
            month = next
        }
        // A balance typed since is what the fund holds, whatever the months above made of it.
        var byMonths = Set<String>()       // only partly typed, and followed from the months
        for pot in pots where balancesAt[pot.name] != nil && !isTax(pot.name) {
            let key = calendar.monthKey(for: thisMonth), new = given(assignedByMonth[key] ?? [], to: pot), more = elsewhere(pot, key)
            // Unless it was typed before the plan was edited: then what it held was worked out with it.
            // (Or it's two funds' that were put together, one of which nobody had typed: that one's part goes by the months.)
            let isTyped = !FundBalance.isPartlyTyped(balancesAt[pot.name])
            if begin == nil ? isTyped : (begin?.point.month != key && isTyped && (balancesAt[pot.name] ?? month) >= (begin.flatMap { calendar.startOfMonth(key: $0.point.month) } ?? month)) || typedAt[pot.name] != balancesAt[pot.name] || abs((ownNow[pot.name] ?? 0) - (opening[pot.name] ?? 0)) > 0.005 {
            let typed = (balances[pot.name] ?? 0) - new.planned - new.extra - more + paidBack(pot, only: key)
            let own = (carry.held[pot.name] ?? 0) - more - (carry.unmoved[pot.name] ?? 0), at = balancesAt[pot.name] ?? thisMonth
            // Followed from when it was typed: money put in since, and purchases as far as it could pay for them. A refund goes back to
            // the fund as far as the fund had paid since; anything more may have gone back to Net, and so did one of what Net paid for.
            func wentToNet(_ entry: LedgerEntry) -> Bool { entry.undoesPurchase(before: calendar.startOfMonth(for: entry.date)) && !paidByPot(entry) }
            let added = (assigned.filter { $0.kind == extra || $0.kind == toFund } + moved).filter { $0.target == pot.name && ($0.date ?? .distantPast) >= at && ($0.date ?? thisMonth) < thisMonth }
            var most = max(0, typed - added.reduce(0) { $0 + $1.amount }), least = most, paidSince = 0.0, short = (month: "", amount: 0.0)
            let changes = added.map { (date: calendar.startOfDay(for: $0.date ?? at), in: $0.amount, out: 0.0, turn: 0) }
                + (potPurchases[pot.name] ?? []).filter { $0.date < thisMonth && !reflected($0) && !wentToNet($0) }.map { (date: $0.date, in: 0.0, out: $0.amount, turn: $0.amount > 0 ? 1 : $0.undoesPurchase(before: max(at, calendar.startOfMonth(for: $0.date))) ? 0 : 2) }
            // Within a month, what's put in pays for its purchases whichever came first, as it does while the month lasts (`Affordability.spokenFor`).
            // A refund of one of them comes after it, and first undoes what the fund couldn't pay for. (Not of one the balance reflects: the fund paid for that.)
            for change in changes.sorted(by: { (calendar.startOfMonth(for: $0.date), $0.turn, $0.date) < (calendar.startOfMonth(for: $1.date), $1.turn, $1.date) }) {
                let month = calendar.monthKey(for: change.date); if short.month != month { short = (month, 0) }
                if change.out < 0 { let undone = change.turn == 2 ? min(-change.out, short.amount) : 0; short.amount -= undone; let back = min(-change.out - undone, paidSince); most -= change.out; least += back; paidSince -= back; continue }
                let paid = min(change.out, least); paidSince += paid; short.amount += change.out - paid
                most = max(0, most + change.in - change.out); least = least + change.in - paid
            }
            paidSinceTyped[pot.name] = paidSince
            var holds = min(most, max(own, least))
            // Typed this month, it has what the plan put in before, too.
            if at >= thisMonth { carry.unmoved[pot.name] = 0 }
            // More than the months above explain came from the money here. First from what's carried on: that comes to the same in the months
            // after, and what the everyday lines left is only ever last month's.
            var fromHere = max(0, holds - own); let taken = fromHere, less = min(fromHere, carry.money)
            carry.money -= less; fromHere -= less; let fewer = min(fromHere, carry.unspent); carry.unspent -= fewer; fromHere -= fewer
            // Then from what the plan had for the pots, and what was only assigned to them.
            for other in pots where fromHere > 0 {
                let planned = min(fromHere, max(0, carry.unmoved[other.name] ?? 0)); carry.unmoved[other.name, default: 0] -= planned; fromHere -= planned
                let only = other.name == pot.name || balancesAt[other.name] != nil ? 0 : min(fromHere, max(0, carry.assigned[other.name] ?? 0)); carry.assigned[other.name, default: 0] -= only; fromHere -= only
                if other.name != pot.name { carry.held[other.name, default: 0] -= planned + only }
            }
            // What was assigned since then was never moved, if there was nothing here to move, and a purchase the balance came down for was
            // paid with something else.
            holds -= min(fromHere, holds, added.reduce(0) { $0 + $1.amount } + max(0, paidBack(pot, only: key)))
            carry.held[pot.name] = holds + more + (carry.unmoved[pot.name] ?? 0)
            fromNet[pot.name, default: 0] += taken - fromHere
            }
            else if !isTyped { byMonths.insert(pot.name) }
            // The balance shows what's left after this month's purchases, not that it paid for all of them.
            func isThisMonths(_ entry: LedgerEntry) -> Bool { entry.date >= thisMonth && !entry.undoesPurchase(before: thisMonth) }
            if outOf(pot, { isThisMonths($0) && reflected($0) }) > 0.005 {
                // (Below zero, what was put in is still there: the purchases were paid some other way.)
                // (What came back this month for an earlier month's purchase is taken off what it paid, but it's one of the things it paid with.)
                let refunded = -(potPurchases[pot.name] ?? []).filter { $0.date >= thisMonth && $0.undoesPurchase(before: thisMonth) && reflected($0) && paidByPot($0) }.total
                let paid = refunded > 0.005 ? min(outOf(pot) { $0.amount > 0 && isThisMonths($0) && reflected($0) }, (fundPaid[pot.name]?[key] ?? 0) + refunded) : paidBack(pot, only: key)
                // (Nobody vouched for a balance that's only partly typed: what's put in it since pays for all of the month's purchases.)
                let unpaid = isTyped ? outOf(pot) { isThisMonths($0) && !reflected($0) } : outOf(pot, isThisMonths) - paid, still = min(max(0, balances[pot.name] ?? 0), max(0, unpaid))
                carry.paysThisMonth[pot.name] = paid + still - new.planned - new.extra + (carry.unmoved[pot.name] ?? 0)
            }
        }
        var start = State(carry: carry, account: account, inPots: inPots, byHandLeft: byHandLeft, kept: kept.sorted(), fromNet: fromNet, potPaid: potPaid, taxLine: pots.first { isTax($0.name) }?.name ?? "", gone: gone)
        start.carry.paysThisMonth = [:]
        for pot in pots {
            let key = calendar.monthKey(for: thisMonth), more = elsewhere(pot, key)
            start.carry.held[pot.name, default: 0] -= more; start.inPots -= more; start.fromNet[pot.name, default: 0] -= rolled(pot, key)
        }
        // Refunds so far this month of earlier purchases are here.
        let returned = refund(purchases.filter { $0.date >= thisMonth && $0.undoesPurchase(before: thisMonth) }, calendar.monthKey(for: thisMonth))
        carry.money = ((carry.money + returned.back) * 100).rounded() / 100
        for (name, amount) in returned.toPots {
            // A balance typed since the refund has it already.
            let there = -(potPurchases[name] ?? []).filter { $0.date >= thisMonth && $0.undoesPurchase(before: thisMonth) && reflected($0) && paidByPot($0) }.total
            // (Not in what the months come to, for one that's followed from them.)
            // (What this month's refunds put in the balance was taken off above, too, unless what it paid this month was worked out with them.)
            let off = carry.paysThisMonth[name] == nil ? min(there, max(0, -(fundPaid[name]?[calendar.monthKey(for: thisMonth)] ?? 0))) : 0
            carry.held[name, default: 0] += byMonths.contains(name) ? amount : max(0, amount - there + off); carry.refunded[name] = max(0, amount - there)
            if let pays = carry.paysThisMonth[name] { carry.paysThisMonth[name] = pays + max(0, amount - there) }
        }
        return (start, carry)
    }

    /// What tax payments took beyond the reserve, as purchases on the tax line: that part came out of Net. One that's among the
    /// entries already, or didn't touch the reserve (so may have been paid by the business), adds nothing.
    static func beyondReserve(_ taxPaid: [(date: Date, amount: Double, fromReserve: Double)], entries: [LedgerEntry], lines: [PlanLine], taxLineName: String) -> [LedgerEntry] {
        guard taxPaid.contains(where: { $0.fromReserve > 0.005 && $0.amount - $0.fromReserve > 0.005 }) else { return [] }
        let name = lines.first { $0.name.caseInsensitiveCompare(taxLineName) == .orderedSame }?.name ?? taxLineName
        var expenses = entries.filter { $0.isPersonalExpense && $0.category.caseInsensitiveCompare(taxLineName) == .orderedSame }
        return taxPaid.compactMap { payment in
            if let twin = expenses.firstIndex(where: { isTwin($0, payment) }) { expenses.remove(at: twin); return nil }
            guard payment.fromReserve > 0.005, payment.amount - payment.fromReserve > 0.005 else { return nil }
            return LedgerEntry(date: payment.date, amount: payment.amount - payment.fromReserve, category: name, isIncome: false, ledgerScope: "personal")
        }
    }
    private static func isTwin(_ entry: LedgerEntry, _ payment: (date: Date, amount: Double, fromReserve: Double)) -> Bool {
        abs(entry.amount - payment.amount) < 1 && abs(entry.date.timeIntervalSince(payment.date)) < 7.5 * 86_400
    }

    /// Last month's flexible money that's free to move to a fund: what its budget left, but never more than what really
    /// stayed once its spending, savings and the money carried on to this month are taken out.
    /// - Parameters:
    ///   - carriedIn: what was still here when that month began (`carry`). saved: Net given to funds, taxes or extra.
    ///   - carriedOut: what it passed on to this month, which can be assigned here instead. rolled: already moved to a fund.
    static func leftover(flexibleLeft: Double, received: Double, carriedIn: Double, spent: Double, saved: Double, carriedOut: Double, rolled: Double) -> Double {
        let stayed = received + carriedIn - spent - saved - carriedOut
        return max(0, ((min(flexibleLeft, stayed) - rolled) * 100 + 0.001).rounded(.down) / 100)
    }
}

/// What a fund's balance, typed by hand, says about the purchases and refunds since it was last typed.
enum FundBalance {
    /// The date for a balance of two funds that were put together, one of which had none typed: `date`, and not a whole second, as a typed one's
    /// always is. It shows what's in the fund by the records. Nobody vouched for it, so money that turns out to be gone can be from there.
    static func partlyTyped(_ date: Date) -> Date { isPartlyTyped(date) ? date : date.addingTimeInterval(-0.5) }
    static func isPartlyTyped(_ date: Date?) -> Bool { date.map { abs($0.timeIntervalSince1970 - $0.timeIntervalSince1970.rounded()) > 0.25 } ?? false }

    /// How much more a fund holds already than its shown balance: what the plan put in it in earlier months, or a refund. A balance typed
    /// higher by that isn't money moved there this month.
    /// - Parameters: held: from `NetCarry`, at the start of the month. given: Net assigned to it this month. entries: its purchases and refunds.
    static func unshown(_ balance: Double, held: Double, given: Double, entries: [LedgerEntry], now: Date, calendar: Calendar = .books) -> Double {
        let month = calendar.startOfMonth(for: now), tomorrow = calendar.endOfDay(for: now)
        let spent = entries.matchingRefunds(calendar: calendar).filter { $0.date >= month && $0.date < tomorrow && !$0.undoesPurchase(before: month) }.total
        return max(0, ((held + given - spent - balance) * 100).rounded() / 100)
    }

    /// - Parameters:
    ///   - old: the balance before; nil when the line wasn't a fund yet. entries: the fund's own purchases and refunds.
    ///   - paid: by month key, how much of its purchases the balance came down for so far. asOf: what it reflects: everything before then.
    /// - Returns: both, as they are now; nil when nothing was typed.
    static func typed(_ balance: Double, was old: Double?, entries: [LedgerEntry], paid: [String: Double], asOf: Date?, now: Date, calendar: Calendar = .books) -> (paid: [String: Double], asOf: Date?)? {
        if let old, abs(balance - old) < 0.005 { return nil }
        let today = calendar.startOfDay(for: now), tomorrow = calendar.endOfDay(for: now), entries = entries.filter { $0.date < tomorrow }
        var paid = paid, unexplained = 0.0, broughtBack: [(month: String, amount: Double)] = []
        if let old {
            // The fund paid for them as far as its balance came down, and a refund went into it as far as it's higher than those purchases
            // would have left it. Today's count again: the balance may have been typed between two of them.
            // (Purchases of more than the balance were paid with what the plan put in as well, which the balance didn't show.)
            let recent = entries.filter { entry in entry.date >= today || asOf.map { entry.date >= $0 } ?? true }
            func isShown(_ date: Date) -> Bool { asOf.map { date < $0 } ?? false }
            var bought = recent.filter { $0.amount > 0 }, refunds: [LedgerEntry] = [], payable = old
            for refund in recent where refund.amount < 0 {
                // Neither it nor its purchase is in the balance yet: together they change nothing.
                guard !isShown(refund.date), let on = refund.refundOf, let whole = refund.refundOfAmount, !isShown(on), let index = bought.firstIndex(where: { $0.date == on && abs($0.amount - whole) < 0.005 || $0.date == on && $0.amount >= -refund.amount - 0.005 }) else { refunds.append(refund); continue }
                bought[index].amount += refund.amount
                let paidFor = calendar.monthKey(for: on), back = calendar.monthKey(for: refund.date), part = min(payable, -refund.amount)
                if paidFor != back { broughtBack += [(paidFor, part), (back, -part)]; payable -= part }
            }
            let key = calendar.monthKey(for: now), last = asOf.map { calendar.monthKey(for: $0.addingTimeInterval(-1)) } ?? key
            // If it has paid for more than was bought in the month it was last typed in, any refund by then came after that: it's in now, too.
            let before = entries.filter { entry in calendar.monthKey(for: entry.date) == last && entry.date < today && asOf.map { entry.date < $0 } ?? false }
            let beyond = max(0, (paid[last] ?? 0) - max(0, before.total)), missed = min(beyond, -before.filter { $0.amount < 0 }.total)
            var returned = min(-refunds.total + missed, max(0, balance - (old - bought.total))), out = old - balance + returned
            func byMonth(_ rows: [LedgerEntry]) -> [(key: String, value: Double)] {
                Dictionary(rows.map { (calendar.monthKey(for: $0.date), abs($0.amount)) }, uniquingKeysWith: +).sorted { $0.key < $1.key }      // it paid for the oldest first
            }
            for (month, amount) in byMonth(refunds) { let part = min(returned, amount); paid[month, default: 0] -= part; returned -= part }
            if returned > 0.005 { paid[last, default: 0] -= returned }
            for (month, amount) in byMonth(bought) { let part = min(max(0, out), amount); paid[month, default: 0] += part; out -= part }
            // Raised again by just what it was lowered without a purchase: that was a mistake. (Also with one today that it came down for as well.)
            let rise = balance - old
            if rise > 0.005, refunds.isEmpty, bought.allSatisfy({ isShown($0.date) }), missed < 0.005, abs(beyond - bought.total - rise) < 0.005 { paid[last, default: 0] -= rise }
            // Lowered with no purchase recorded for it yet: most likely it's on its way (from the bank, or typed next).
            if out > 0.005 { unexplained = out; paid[key, default: 0] += out }
            paid = paid.mapValues { ($0 * 100).rounded() / 100 }
        }
        let new = entries.filter { entry in asOf.map { entry.date >= $0 } ?? true }
        if let old, balance > old, min(old, new.total) > 0.005 { return (paid, asOf) }      // an empty fund paid for none of them
        // What was bought in one month and brought back in another is in the balance now, both of it.
        for (month, amount) in broughtBack { paid[month] = (((paid[month] ?? 0) + amount) * 100).rounded() / 100 }
        // One recorded today is reflected, and so is one the balance came down for; any other still to be recorded today isn't.
        return (paid, unexplained > 0 || entries.contains { $0.date >= today } ? tomorrow : today)
    }
}

extension Int {
    /// "1st", "22nd"… (English; used in money-logic messages that also run in tests).
    var ordinalString: String {
        let tens = self % 100, ones = self % 10
        let suffix = (11...13).contains(tens) ? "th" : ones == 1 ? "st" : ones == 2 ? "nd" : ones == 3 ? "rd" : "th"
        return "\(self)\(suffix)"
    }
}

// (See `KeyedDecodingContainer.value` in Checkpoint.swift.)
extension NetCarry.Carry {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self); self.init()
        money = try c.value(.money, money); unspent = try c.value(.unspent, unspent); paidAhead = try c.value(.paidAhead, paidAhead); held = try c.value(.held, held); counted = try c.value(.counted, counted); unmoved = try c.value(.unmoved, unmoved); stillShown = try c.value(.stillShown, stillShown); assigned = try c.value(.assigned, assigned); freed = try c.value(.freed, freed); over = try c.value(.over, over); paidOver = try c.value(.paidOver, paidOver); paidWithin = try c.value(.paidWithin, paidWithin); paysThisMonth = try c.value(.paysThisMonth, paysThisMonth); refunded = try c.value(.refunded, refunded)
    }
}
