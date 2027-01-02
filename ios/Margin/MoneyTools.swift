import SwiftUI
import SwiftData

/// Numbers several money tools share, computed the same way everywhere.
struct MoneyFacts {
    let entries: [LedgerEntry]
    let lines: [PlanLine]
    /// The whole monthly plan.
    let planned: Double
    /// The part of a typical month's tax line that has come from Gross over the last year. A note only: no plan counts on it.
    let usualTaxFromGross: Double
    /// This month's plan less the tax already set aside from received Gross and the bills already paid last month.
    let plannedFromNetThisMonth: Double
    let taxFromGrossThisMonth: Double
    /// Received money against the plan, with booked work beside it.
    let forecast: [ForecastMonth]
    /// Net from earlier months that's still here, and this month's bills already paid last month.
    let carry: NetCarry.Carry
    /// This month's Net, and what's carried in, that no assignment has a use for yet.
    let leftToAssign: Double
    let spokenFor: Affordability.SpokenFor
    let coverage: PlanCoverage
    /// How much of the flexible budget received money pays for; nil when no pay has been recorded.
    let funding: FlexibleFunding?
    /// What last month's flexible lines left, as far as recorded spending shows. Safe to Spend can use it; the forecast can't.
    let unspentLastMonth: Double
    /// Some Net has been recorded, so received money says something about the plan.
    let tracksPay: Bool
    /// The earliest booked job still expected to pay after `now`.
    let nextIncome: Date?

    init(transactions: [Transaction], categories: [BudgetCategory], bookedJobs: [BookedJob], allocations: [NetAllocation], taxPayments: [EstimatedTaxPayment], trips: [MileageTrip], settings: FinanceSettings?,
         now: Date = .now, months: Int = 6) {
        let calendar = Calendar.books
        entries = transactions.ledgerEntries
        lines = categories.map(\.planLine)
        planned = categories.reduce(0) { $0 + $1.monthlyLimit }
        let taxLineName = settings?.taxLineName ?? "Tax reserve"
        let taxLine = categories.filter { $0.name.caseInsensitiveCompare(taxLineName) == .orderedSame }.reduce(0) { $0 + $1.monthlyLimit }
        let setAsides = allocations.filter { $0.kind == AllocationKinds.grossTax && $0.amount > 0 }
        let byMonth = NetAssignment.taxSetAside(entries: entries, allocations: allocations, now: now)
        // Bookings would have tax set aside too, if they paid, only for someone who has done so in the last year.
        let yearAgo = calendar.date(byAdding: .year, value: -1, to: now) ?? now
        let setsAside = setAsides.contains { $0.date >= yearAgo }
        let rate = setsAside ? EstimatedTax.forecastSetAsideRate(entries: entries, trips: trips.entries(bookings: bookedJobs), profile: settings?.taxProfile ?? TaxProfile(), now: now) : 0
        // A typical month's set-aside: the rate applied to the last year's average monthly Gross.
        let yearGrosses = entries.filter { $0.isGross && $0.date >= yearAgo && $0.date < calendar.endOfDay(for: now) }
        // Averaged over the months the ledger actually covers (bank history may only reach back a few months), at most
        // 12. Counted from the earliest entry of any kind, so a lone recent job isn't treated as every month's income.
        let monthsOnRecord = entries.filter { $0.date >= yearAgo && !$0.isOpening }.map(\.date).min().map { min(12, max(1, calendar.monthsBetween($0, now) + 1)) } ?? 12
        usualTaxFromGross = min(taxLine, rate * yearGrosses.total / Double(monthsOnRecord))
        taxFromGrossThisMonth = min(taxLine, byMonth[calendar.monthKey(for: now)] ?? 0)
        let expected = BookedJob.expectedIncome(bookedJobs, entries: entries)
        carry = NetAssignment.carry(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, now: now)
        spokenFor = NetAssignment.spokenFor(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, carry: carry, now: now)
        leftToAssign = NetAssignment.leftToAssign(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, carry: carry, spokenFor: spokenFor, now: now)
        plannedFromNetThisMonth = max(0, planned - taxFromGrossThisMonth - carry.paidAheadTotal)
        forecast = CashFlowForecast.months(entries: entries, booked: expected, plannedMonthly: planned, now: now, count: months,
                                           carriedIn: carry.money, paycheck: NetAssignment.paycheck(settings, entries: entries, now: now), paidAhead: carry.paidAheadTotal, taxLine: taxLine, setAsideByMonth: byMonth, setAsideRate: rate, spokenFor: spokenFor)
        // The same six months on every screen, however many this one asked for.
        coverage = PlanCoverage.compute(months: Array(forecast.prefix(6)), lines: lines, taxLineName: taxLineName, paidAhead: carry.paidAhead, now: now)
        funding = NetAssignment.funding(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, carry: carry, spokenFor: spokenFor, now: now)
        tracksPay = funding != nil
        unspentLastMonth = NetAssignment.unspentHere(carry, net: NetAssignment.monthNet(entries, now: now) + carry.money, entries: entries, allocations: allocations, settings: settings, now: now)
        nextIncome = expected.map(\.expectedDate).filter { $0 > now }.min()
    }
}

/// A Double typed as money. Blank or unparseable text leaves the value unchanged until it is valid.
struct MoneyField: View {
    let title: String
    @Binding var value: Double
    var body: some View {
        LabeledContent(title) {
            TextField(title, value: $value, format: .number.precision(.fractionLength(0...2))).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Today entry points

/// The planning tools, reachable from Today.
struct MoneyToolsCard: View {
    @Environment(\.dynamicTypeSize) private var textSize
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Money tools").font(.headline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: textSize.isAccessibilitySize ? 1 : 2), spacing: 10) {
                tool("Steady paycheck", "calendar.badge.clock") { SteadyPaycheckView() }
                tool("Taxes", "percent") { TaxPlannerView() }
                tool("Debt payoff", "creditcard.fill") { DebtPayoffView() }
                tool("Net worth", "chart.line.uptrend.xyaxis") { NetWorthView() }
                tool("Mileage", "car.fill") { MileageView() }
                tool("Week in review", "calendar") { CheckInView() }
            }
        }.marginCard()
    }
    private func tool<Destination: View>(_ title: String, _ icon: String, @ViewBuilder destination: @escaping () -> Destination) -> some View {
        NavigationLink { destination() } label: {
            HStack(spacing: 8) { Image(systemName: icon).frame(minWidth: 22); Text(title).font(.subheadline.bold()).lineLimit(2).minimumScaleFactor(0.8).multilineTextAlignment(.leading); Spacer(minLength: 0) }
                .padding(12).frame(maxWidth: .infinity).background(Color.marginLime.opacity(0.35), in: RoundedRectangle(cornerRadius: 13))
        }.buttonStyle(.plain)
    }
}

/// "You have $X of Net to assign" on Today, when this month's Net isn't all assigned.
struct LeftToAssignCard: View {
    /// `MoneyFacts.leftToAssign`.
    let left: Double

    var body: some View {
        if left > 0.5 {
            NavigationLink { AssignNetView() } label: {
                HStack(spacing: 13) {
                    Image(systemName: "tray.and.arrow.down.fill").frame(width: 42, height: 42).background(Color.marginLime.opacity(0.5), in: RoundedRectangle(cornerRadius: 13))
                    VStack(alignment: .leading, spacing: 3) { Text("\(left.money) of Net to assign").font(.headline); Text("Give every dollar a job: bills first, then taxes and funds").font(.caption).foregroundStyle(.secondary) }
                    Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }.marginCard()
            }.buttonStyle(.plain)
        }
    }
}

/// Everything here works from `transactions.ledgerEntries`: reading those once is far quicker than reading the records again
/// for each figure.
enum NetAssignment {
    /// Allocation kinds that come out of this month's Net (a rollover or a set-aside from Gross doesn't).
    static func isFromNet(_ kind: String) -> Bool { AllocationKinds.isFromNet(kind) }

    static func monthNet(_ entries: [LedgerEntry], now: Date = .now) -> Double {
        monthNet(personalNets(entries), now: now)
    }
    static func monthNet(_ nets: [(date: Date, amount: Double)], now: Date = .now) -> Double {
        let calendar = Calendar.books, start = calendar.startOfMonth(for: now), end = calendar.endOfDay(for: now)
        return nets.filter { $0.date >= start && $0.date < end }.reduce(0) { $0 + $1.amount }
    }
    static func assignedThisMonth(_ allocations: [NetAllocation], now: Date = .now) -> [NetAllocation] {
        let key = Calendar.books.monthKey(for: now)
        return allocations.filter { isFromNet($0.kind) && $0.monthKey == key }
    }
    /// What this month's plan was given so far, by line. (Not what went in a fund that's a bill or an everyday line now: a goal of its name has it.)
    static func towardPlan(_ thisMonth: [NetAllocation], categories: [BudgetCategory], taxLineName: String) -> [String: Double] {
        let notPots = Set(categories.filter { !$0.isFund && $0.name.caseInsensitiveCompare(taxLineName) != .orderedSame }.map(\.name))
        return Dictionary(thisMonth.filter { $0.kind != AllocationTarget.Kind.extra.rawValue && !($0.kind == AllocationTarget.Kind.fund.rawValue && notPots.contains($0.target)) }.map { ($0.target, $0.amount) }, uniquingKeysWith: +)
    }
    /// Lines deleted since, with what they planned while they were there.
    static func deletedLines(besides lines: [BudgetCategory]) -> [DeletedLine] {
        guard let context = lines.lazy.compactMap(\.modelContext).first, let changes = try? context.fetch(FetchDescriptor<LineChange>()) else { return [] }
        return changes.deletedLines()
    }
    /// Net received in earlier months that's still here and unassigned (see `NetCarry`).
    /// - Parameter nets: the transfers to work it out for, if they aren't the recorded ones (an edit being made).
    static func carry(entries: [LedgerEntry], nets: [(date: Date, amount: Double)]? = nil, categories: [BudgetCategory], allocations: [NetAllocation], taxPayments: [EstimatedTaxPayment], settings: FinanceSettings?,
                      now: Date = .now) -> NetCarry.Carry {
        let context = categories.lazy.compactMap(\.modelContext).first
        func all<T: PersistentModel>(_ type: T.Type) -> [T] { (try? context?.fetch(FetchDescriptor<T>())) ?? [] }
        let changes = all(LineChange.self)
        return NetCarry.carry(records(entries: entries, nets: nets, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, deleted: changes.deletedLines(), gone: changes.deletedEntries, now: now),
                              checkpoints: changes.checkpoints, ended: changes.potEnds(lines: categories.map(\.planLine), goals: all(SavingsGoal.self).map(\.name)), now: now)
    }
    static func records(entries: [LedgerEntry], nets: [(date: Date, amount: Double)]? = nil, categories: [BudgetCategory], allocations: [NetAllocation], taxPayments: [EstimatedTaxPayment], settings: FinanceSettings?,
                        deleted: [DeletedLine], gone: [String: [String: Int]] = [:], now: Date = .now) -> NetCarry.Records {
        // Always in the same order, which decides the pot that's short when they can't all be right.
        let categories = categories.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        let calendar = Calendar.books, taxLineName = settings?.taxLineName ?? "Tax reserve", setAside = taxSetAside(entries: entries, allocations: allocations, now: now), entries = entries.asPlanned(deleted)
        var balances = Dictionary(categories.filter(\.isFund).map { ($0.name, $0.fundBalance) }, uniquingKeysWith: +)
        if let tax = categories.first(where: { $0.name.caseInsensitiveCompare(taxLineName) == .orderedSame }) {
            balances[tax.name] = (settings?.taxReserveAdjustment ?? 0) + setAside.values.reduce(0, +) + allocations.filter { $0.kind == AllocationTarget.Kind.tax.rawValue }.reduce(0) { $0 + $1.amount }
        }
        // Money there when tracking began is what earlier months left, whatever was recorded in them.
        let there = entries.filter { $0.isOpening && $0.ledgerScope == "personal" }
        // It's dated the day before a month; far enough east, that moment is in the month already.
        let opening = there.map(\.date).max().flatMap { calendar.date(byAdding: .day, value: 15, to: $0) }.map { (start: calendar.startOfMonth(for: $0), amount: there.reduce(0) { $0 + $1.amount }) }
        return NetCarry.Records(nets: (nets ?? personalNets(entries)).filter { $0.date >= opening?.start ?? .distantPast }, entries: entries, lines: categories.map(\.planLine), removed: deleted.map(\.line),
                       assigned: allocations.filter { isFromNet($0.kind) }.map { NetAssigned(month: $0.monthKey, target: $0.target, kind: $0.kind, amount: $0.amount, date: $0.date) },
                       taxLineName: taxLineName, setAside: setAside, balances: balances,
                       balancesAt: Dictionary(categories.filter(\.isFund).compactMap { fund in fund.fundBalanceDate.map { (fund.name, $0) } }, uniquingKeysWith: min),
                       fundPaid: Dictionary(categories.filter(\.isFund).map { ($0.name, $0.fundPaid) }, uniquingKeysWith: { $0.merging($1, uniquingKeysWith: +) }),
                       moved: allocations.filter { $0.kind == AllocationKinds.rollover }.map { NetAssigned(month: calendar.monthKey(for: $0.date), target: $0.target, kind: $0.kind, amount: $0.amount, date: $0.date) },
                       taxPaid: paid(taxPayments, now: now), deleted: gone, opening: opening)
    }
    static func paid(_ payments: [EstimatedTaxPayment], now: Date = .now) -> [(date: Date, amount: Double, fromReserve: Double)] {
        EstimatedTaxPayment.posted(payments, through: now).map { ($0.date, $0.amount, $0.reserveUsed) }
    }
    /// Last month's unspent flexible money, less what has since been moved to a fund.
    static func unspent(_ carry: NetCarry.Carry, allocations: [NetAllocation], now: Date = .now) -> Double {
        let calendar = Calendar.books, previous = calendar.date(byAdding: .month, value: -1, to: calendar.startOfMonth(for: now)).map { calendar.monthKey(for: $0) }
        return max(0, carry.unspent - allocations.filter { $0.kind == AllocationKinds.rollover && $0.monthKey == previous }.reduce(0) { $0 + $1.amount })
    }
    /// The same, as far as it isn't in this month's paycheck: someone who pays themselves from a buffer put it there, and got it back.
    static func unspentHere(_ carry: NetCarry.Carry, net: Double, entries: [LedgerEntry], allocations: [NetAllocation], settings: FinanceSettings?, now: Date = .now) -> Double {
        FlexibleFunding.unspent(unspent(carry, allocations: allocations, now: now), net: net, paycheck: paycheck(settings, entries: entries, now: now))
    }
    /// Tax set aside from Gross that has arrived, by the month it counts in: the later of its job's month and the month it was
    /// made. A job whose payment is dated ahead hasn't funded anything yet.
    static func taxSetAside(entries: [LedgerEntry], allocations: [NetAllocation], now: Date = .now) -> [String: Double] {
        let calendar = Calendar.books, end = calendar.endOfDay(for: now)
        let ahead = Set(entries.filter { $0.isIncome && $0.incomeKind == "gross" && $0.date >= end }.compactMap { $0.jobID?.uuidString })
        return Dictionary(allocations.filter { $0.kind == AllocationKinds.grossTax && $0.amount > 0 && !ahead.contains($0.target) }
            .map { (max($0.monthKey, calendar.monthKey(for: $0.date)), $0.amount) }, uniquingKeysWith: +)
    }
    /// Personal Net transfers as (date, amount), so a "what if" edit can be worked out with the same rules. (Money there when tracking
    /// began is no month's Net: `NetCarry.Records.opening`.)
    static func personalNets(_ entries: [LedgerEntry]) -> [(date: Date, amount: Double)] {
        entries.filter { $0.isNet && $0.ledgerScope == "personal" }.map { ($0.date, $0.amount) }
    }
    /// This month's paycheck for someone paying themselves from an income buffer: money received earlier.
    static func paycheck(_ settings: FinanceSettings?, entries: [LedgerEntry], now: Date) -> Double {
        guard let settings, settings.incomeBuffer > 0 else { return 0 }
        let paycheck = SteadyPaycheck.inUse(chosen: settings.monthlyPaycheck, entries: entries, now: now)
        // An amount the person typed is taken at their word. One only suggested, not until the buffer could pay it.
        return settings.monthlyPaycheck > 0 || settings.incomeBuffer + 0.005 >= paycheck ? paycheck : 0
    }
    /// This month's money that's beyond the plan: saved, spent or promised.
    static func spokenFor(entries: [LedgerEntry], categories: [BudgetCategory], allocations: [NetAllocation], taxPayments: [EstimatedTaxPayment], settings: FinanceSettings?, carry: NetCarry.Carry, now: Date) -> Affordability.SpokenFor {
        let lines = categories.map(\.planLine), taxLineName = settings?.taxLineName ?? "Tax reserve", key = Calendar.books.monthKey(for: now)
        let taxLine = lines.filter { $0.name.caseInsensitiveCompare(taxLineName) == .orderedSame }.reduce(0) { $0 + $1.monthlyLimit }
        return Affordability.spokenFor(entries: entries + NetCarry.beyondReserve(paid(taxPayments, now: now), entries: entries, lines: lines, taxLineName: taxLineName), lines: lines,
                                       assigned: assignedThisMonth(allocations, now: now).map { ($0.target, $0.kind, $0.amount) }, taxLineName: taxLineName,
                                       taxFromGross: min(taxLine, taxSetAside(entries: entries, allocations: allocations, now: now)[key] ?? 0),
                                       held: carry.canPay, counted: carry.counted, paidAhead: carry.paidAhead, now: now)
    }
    /// How much of this month's flexible budget received money pays for. Nil when no Net has been recorded.
    static func funding(entries: [LedgerEntry], categories: [BudgetCategory], allocations: [NetAllocation], taxPayments: [EstimatedTaxPayment], settings: FinanceSettings?, carry known: NetCarry.Carry? = nil,
                        spokenFor worked: Affordability.SpokenFor? = nil, now: Date = .now) -> FlexibleFunding? {
        let calendar = Calendar.books, end = calendar.endOfDay(for: now), key = calendar.monthKey(for: now)
        guard entries.contains(where: { ($0.isNet || $0.isOpening) && $0.ledgerScope == "personal" && $0.date < end }) else { return nil }
        let carry = known ?? carry(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, now: now)
        let taxLineName = settings?.taxLineName ?? "Tax reserve"
        let taxLine = categories.filter { $0.name.caseInsensitiveCompare(taxLineName) == .orderedSame }.reduce(0) { $0 + $1.monthlyLimit }
        let setAside = min(taxLine, taxSetAside(entries: entries, allocations: allocations, now: now)[key] ?? 0)
        let mine = assignedThisMonth(allocations, now: now)
        let spokenFor = worked ?? spokenFor(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, carry: carry, now: now)
        let here = max(monthNet(entries, now: now) + carry.money, paycheck(settings, entries: entries, now: now))
        let usable = unspentHere(carry, net: monthNet(entries, now: now) + carry.money, entries: entries, allocations: allocations, settings: settings, now: now)
        return FlexibleFunding.of(flexible: categories.filter(\.isFlexible).reduce(0) { $0 + $1.monthlyLimit },
                                  planned: categories.reduce(0) { $0 + $1.monthlyLimit } - setAside - carry.paidAheadTotal,
                                  inHand: here - spokenFor.saved, overspent: spokenFor.overspent, saved: spokenFor.saved, unspent: usable,
                                  assigned: mine.filter { $0.kind == AllocationTarget.Kind.flexible.rawValue }.reduce(0) { $0 + $1.amount },
                                  elsewhere: spokenFor.elsewhere)
    }
    /// What the widget shows until the app is next opened, counting Net dated later this month from its day on.
    static func widgetSnapshot(entries: [LedgerEntry], categories: [BudgetCategory], allocations: [NetAllocation], taxPayments: [EstimatedTaxPayment], settings: FinanceSettings?, now: Date) -> WidgetSnapshot {
        let calendar = Calendar.books, end = calendar.endOfDay(for: now)
        func funding(_ day: Date) -> FlexibleFunding? { Self.funding(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, now: day) }
        let later = Set(personalNets(entries).filter { $0.date >= end && calendar.isSameMonth($0.date, now) }.map { calendar.startOfDay(for: $0.date) }).sorted()
        return WidgetSnapshot(entries: entries, lines: categories.map(\.planLine), funding: funding(now),
                              laterFunding: later.compactMap { day in funding(day).map { .init(day: calendar.component(.day, from: day), funding: $0) } }, now: now)
    }
    /// The same from the store, for forms that need it once.
    @MainActor static func leftToAssign(in context: ModelContext, now: Date = .now) -> Double {
        leftToAssign(entries: BudgetEditor.all(Transaction.self, context).ledgerEntries, categories: BudgetEditor.all(BudgetCategory.self, context), allocations: BudgetEditor.all(NetAllocation.self, context),
                     taxPayments: BudgetEditor.all(EstimatedTaxPayment.self, context), settings: FinanceSettings.pick(BudgetEditor.all(FinanceSettings.self, context)), now: now)
    }
    @MainActor static func carry(in context: ModelContext, now: Date = .now) -> NetCarry.Carry {
        carry(entries: BudgetEditor.all(Transaction.self, context).ledgerEntries, categories: BudgetEditor.all(BudgetCategory.self, context), allocations: BudgetEditor.all(NetAllocation.self, context),
              taxPayments: BudgetEditor.all(EstimatedTaxPayment.self, context), settings: FinanceSettings.pick(BudgetEditor.all(FinanceSettings.self, context)), now: now)
    }
    /// `FundBalance.unshown` for the fund with this name; 0 when there's none.
    @MainActor static func unshown(_ name: String, in context: ModelContext, now: Date = .now) -> Double {
        let categories = BudgetEditor.all(BudgetCategory.self, context), key = Calendar.books.monthKey(for: now)
        guard let fund = categories.first(where: { $0.isFund && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return 0 }
        let entries = BudgetEditor.all(Transaction.self, context).ledgerEntries, allocations = BudgetEditor.all(NetAllocation.self, context), carry = carry(in: context, now: now)
        let given = allocations.filter { $0.monthKey == key && $0.target == fund.name && [AllocationTarget.Kind.fund.rawValue, AllocationTarget.Kind.extra.rawValue].contains($0.kind) }.reduce(0) { $0 + $1.amount }
        return FundBalance.unshown(fund.fundBalance, held: carry.held[fund.name] ?? 0, given: given, entries: entries.filter { $0.isPersonalExpense && $0.category == fund.name }, now: now)
    }
    /// Net that's here and has no job yet. What was spent past the plan, or on a line that's gone, isn't here any more.
    static func leftToAssign(entries: [LedgerEntry], categories: [BudgetCategory], allocations: [NetAllocation], taxPayments: [EstimatedTaxPayment], settings: FinanceSettings?, carry known: NetCarry.Carry? = nil,
                             spokenFor worked: Affordability.SpokenFor? = nil, now: Date = .now) -> Double {
        let carry = known ?? carry(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, now: now)
        let spokenFor = worked ?? spokenFor(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, carry: carry, now: now)
        return max(0, monthNet(entries, now: now) + carry.money - assignedThisMonth(allocations, now: now).reduce(0) { $0 + $1.amount } - spokenFor.notAssigned)
    }
}

/// At the start of a month: move last month's unspent flexible money into a fund.
struct RolloverCard: View {
    @Environment(\.modelContext) private var context
    @Query private var settingsList: [FinanceSettings]
    @Query private var goals: [SavingsGoal]
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var lineChanges: [LineChange]
    let transactions: [Transaction]; let categories: [BudgetCategory]
    @State private var fundName = ""; @State private var problem: String?

    private var previousMonth: Date { Calendar.books.date(byAdding: .month, value: -1, to: Calendar.books.startOfMonth(for: .now)) ?? .now }
    private var previousKey: String { Calendar.books.monthKey(for: previousMonth) }
    /// Unspent flexible money last month, but never more than really stayed free: Net, minus spending, minus Net already
    /// given to funds, taxes, or extra (those create no transactions, but the money is spoken for).
    private var leftover: Double {
        let prev = transactions.filter { Calendar.books.isSameMonth($0.date, previousMonth) }
        guard !prev.isEmpty else { return 0 }
        let deleted = NetAssignment.deletedLines(besides: categories)
        let everyday = categories.map(\.planLine).planned(in: previousKey, removed: deleted.map(\.line)).filter(\.isFlexible)
        let flexibleNames = Set(everyday.map(\.name))
        let personalSpend = prev.filter { !$0.isIncome && $0.ledgerScope == "personal" }.reduce(0) { $0 + $1.amount }
        let flexibleSpend = max(0, transactions.ledgerEntries.asPlanned(deleted).filter { $0.isPersonalExpense && flexibleNames.contains($0.category) && Calendar.books.isSameMonth($0.date, previousMonth) && !$0.undoesPurchase(before: Calendar.books.startOfMonth(for: previousMonth)) }.total)
        let net = prev.filter { $0.isIncome && $0.incomeKind == "net" }.reduce(0) { $0 + $1.amount }
        let given = allocations.filter { $0.monthKey == previousKey && $0.kind == AllocationTarget.Kind.flexible.rawValue }.reduce(0) { $0 + $1.amount }
        let flexibleLeft = max(everyday.reduce(0) { $0 + $1.monthlyLimit }, given) - flexibleSpend
        let spokenFor: Set<String> = [AllocationTarget.Kind.fund.rawValue, AllocationTarget.Kind.tax.rawValue, AllocationTarget.Kind.extra.rawValue]
        let setAside = allocations.filter { $0.monthKey == previousKey && spokenFor.contains($0.kind) }.reduce(0) { $0 + $1.amount }
        // A rollover already made for that month (perhaps on another device whose settings haven't synced yet).
        let rolled = allocations.filter { $0.monthKey == previousKey && $0.kind == "rollover" }.reduce(0) { $0 + $1.amount }
        // What last month passed on can be assigned this month instead, so it isn't leftover to roll.
        let settings = FinanceSettings.pick(settingsList), entries = transactions.ledgerEntries
        let carry = NetAssignment.carry(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings)
        let carriedBefore = NetAssignment.carry(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, now: previousMonth).money
        return min(NetAssignment.unspent(carry, allocations: allocations), NetCarry.leftover(flexibleLeft: flexibleLeft, received: net, carriedIn: carriedBefore, spent: personalSpend, saved: setAside, carriedOut: max(0, carry.money - carry.freed), rolled: rolled))
    }
    private var funds: [String] { categories.filter(\.isFund).map(\.name).sorted() }

    var body: some View {
        let _ = lineChanges.count     // a deleted line's plan may arrive from iCloud after the deletion
        // Checked first: `leftover` walks every transaction, and most of the time there's nothing to offer.
        if let settings = FinanceSettings.pick(settingsList), !funds.isEmpty, settings.lastRolloverMonthKey < previousKey, case let amount = leftover, amount >= 1 {
            VStack(alignment: .leading, spacing: 10) {
                Label("\(previousMonth.formatted(.dateTime.month(.wide))) left \(amount.money) unspent", systemImage: "arrow.uturn.right.circle.fill").font(.headline)
                // Always a real fund (the state starts empty until onAppear picks one).
                Picker("Move it to", selection: Binding(get: { funds.contains(fundName) ? fundName : (funds.contains(settings.surplusTarget) ? settings.surplusTarget : funds[0]) }, set: { fundName = $0 })) {
                    ForEach(funds, id: \.self) { Text($0).tag($0) }
                }
                HStack {
                    Button("Move \(amount.money)") {
                        let target = funds.contains(fundName) ? fundName : funds.contains(settings.surplusTarget) ? settings.surplusTarget : funds[0]
                        addToFundOrGoal(target, amount: amount, categories: categories, goals: goals)
                        context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: previousMonth, target: target, kind: "rollover", amount: amount))
                        settings.lastRolloverMonthKey = previousKey; problem = BudgetEditor.saveProblem(context)
                    }.buttonStyle(.borderedProminent).tint(.marginInk)
                    Button("Not now") { settings.lastRolloverMonthKey = previousKey; try? context.save() }.buttonStyle(.bordered)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).marginCard().saveProblem($problem)
            .onAppear { if !funds.contains(fundName) { fundName = funds.contains(settings.surplusTarget) ? settings.surplusTarget : funds[0] } }
        }
    }
}

// MARK: - Assign Net

/// Asked when a fund's or goal's balance is raised by hand. Only the person knows whether that money was just moved out of
/// this month's Net (then it can't also be left to assign) or was saved already.
struct MovedFromNetToggle: View {
    let raise: Double; let left: Double
    @Binding var isOn: Bool

    static func applies(raise: Double, left: Double) -> Bool { min(raise, left) > 0.005 }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("This came from Net recorded here", isOn: $isOn).accessibilityIdentifier("movedFromNet")
            Text(isOn ? "Takes \(min(raise, left).moneyExact) off what’s left to assign. Undo that part in Assign Net." : "Off means the money was already saved, so what’s left to assign stays the same.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct AssignNetView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Transaction.date, order: .reverse) private var transactions: [Transaction]
    @Query private var categories: [BudgetCategory]
    @Query private var goals: [SavingsGoal]
    @Query private var bookedJobs: [BookedJob]
    @Query(sort: \NetAllocation.date, order: .reverse) private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var lineChanges: [LineChange]
    @Query private var settingsList: [FinanceSettings]
    @Query private var trips: [MileageTrip]
    /// What an undo couldn't give back, for the alert.
    @State private var stillAssigned: String?; @State private var problem: String?
    /// Amounts the person typed over the suggestion, by line id.
    @State private var overrides: [String: String] = [:]

    private var settings: FinanceSettings? { FinanceSettings.pick(settingsList) }
    private var monthStart: Date { Calendar.books.startOfMonth(for: .now) }
    private var thisMonth: [NetAllocation] { NetAssignment.assignedThisMonth(allocations) }
    private var surplusOptions: [String] { Array(Set(categories.filter(\.isFund).map(\.name) + goals.map(\.name))).sorted() }

    private func suggestions(_ facts: MoneyFacts) -> [AllocationLine] {
        var assigned = NetAssignment.towardPlan(thisMonth, categories: categories, taxLineName: settings?.taxLineName ?? "Tax reserve")
        // Tax set aside from this month's job payments already covers that much of the month's tax line.
        let key = Calendar.books.monthKey(for: .now), taxLineSetting = settings?.taxLineName ?? "Tax reserve"
        // The plan line's own spelling, so a "Tax Reserve" line still matches a "Tax reserve" setting.
        let taxLine = categories.first { $0.name.caseInsensitiveCompare(taxLineSetting) == .orderedSame }?.name ?? taxLineSetting
        assigned[taxLine, default: 0] += NetAssignment.taxSetAside(entries: facts.entries, allocations: allocations)[key] ?? 0
        // Bills for this month already paid last month don't need any of this month's Net.
        for (name, amount) in facts.carry.paidAhead { assigned[name, default: 0] += amount }
        let entries = facts.entries
        var spent = Dictionary(entries.filter { $0.isPersonalExpense && Calendar.books.isDate($0.date, equalTo: .now, toGranularity: .month) && !$0.undoesPurchase(before: monthStart) }
            .map { ($0.category, $0.amount) }, uniquingKeysWith: +)
        for category in categories { if let day = category.dueDay { spent[category.name] = BillPayments.paid(category.name, dueDay: day, planned: category.monthlyLimit, in: .now, entries: entries, now: .now) } }
        let targets = NetAllocator.targets(lines: categories.map(\.planLine), taxLineName: settings?.taxLineName ?? "Tax reserve", assigned: assigned, spent: spent)
        let surplus = settings.map(\.surplusTarget).flatMap { surplusOptions.contains($0) ? $0 : nil }
        return NetAllocator.suggest(amount: facts.leftToAssign, targets: targets, now: .now, nextIncome: facts.nextIncome, surplusTarget: surplus)
    }
    /// Blank means 0; anything else must be a valid amount.
    private func amount(for line: AllocationLine) -> Double? {
        guard let text = overrides[line.id] else { return line.amount }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? 0 : planningNumber(trimmed)
    }

    var body: some View {
        let _ = lineChanges.count     // a deleted line's plan may arrive from iCloud after the deletion
        // Computed once: MoneyFacts walks every transaction, and this runs on every keystroke below.
        let facts = MoneyFacts(transactions: transactions, categories: categories, bookedJobs: bookedJobs, allocations: allocations, taxPayments: taxPayments, trips: trips, settings: settings)
        let left = facts.leftToAssign, lines = suggestions(facts), chosen = lines.map(amount(for:)), total = chosen.compactMap { $0 }.reduce(0, +)
        let valid = !chosen.contains(nil) && total > 0.005 && total <= left + 0.005
        Form {
            Section {
                LabeledContent("Net received this month", value: NetAssignment.monthNet(facts.entries).money)
                let carried = facts.carry.money
                if carried > 0.005 { LabeledContent("Still here from earlier, not yet assigned", value: carried.money) }
                LabeledContent("Already assigned", value: thisMonth.reduce(0) { $0 + $1.amount }.money)
                if facts.spokenFor.notAssigned > 0.005 { LabeledContent("Spent beyond your plan", value: facts.spokenFor.notAssigned.money) }
                LabeledContent("Left to assign", value: left.money).bold()
            } footer: { Text("Assigning doesn’t move money. It decides what this month’s Net is for, so bills and taxes are covered before it gets spent.") }

            if left <= 0.005 {
                Section { Label("Every dollar of this month’s Net has a job.", systemImage: "checkmark.seal.fill").foregroundStyle(.green) }
            } else if lines.isEmpty {
                Section { Text("Your plan is fully covered this month. Choose a fund below for anything extra.").foregroundStyle(.secondary) }
            } else {
                Section {
                    ForEach(lines) { line in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(line.kind == .extra ? "Extra → \(line.name)" : line.name).font(.subheadline.bold())
                                Spacer()
                                TextField("0", text: Binding(get: { overrides[line.id] ?? String(format: "%.2f", line.amount) }, set: { overrides[line.id] = $0 }))
                                    .keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(maxWidth: 110)
                            }
                            Text(line.reason).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("Total", value: total.moneyExact)
                    if total > left + 0.005 { Text("That’s more than the \(left.moneyExact) left to assign.").font(.caption).foregroundStyle(.red) }
                    Button("Assign \(total.money)") { assign(lines, amounts: chosen.map { $0 ?? 0 }) }.bold().frame(maxWidth: .infinity).disabled(!valid)
                } header: { Text("Suggested") } footer: { Text("Bills due before your next expected job come first, then taxes, then funds, then the rest of the plan.") }
            }

            if let settings {
                Section {
                    Picker("Once the plan is covered", selection: Binding(get: { settings.surplusTarget }, set: { settings.surplusTarget = $0; try? context.save(); overrides = [:] })) {
                        Text("Leave it unassigned").tag("")
                        ForEach(surplusOptions, id: \.self) { Text($0).tag($0) }
                    }
                } footer: { Text("Extra Net goes here after every plan line is covered.") }
            }

            let batches = Dictionary(grouping: thisMonth, by: \.batchID).sorted { ($0.value.first?.date ?? .distantPast) > ($1.value.first?.date ?? .distantPast) }
            if !batches.isEmpty {
                Section("Assigned this month") {
                    ForEach(batches, id: \.key) { batch in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack { Text(batch.value.first?.date.formatted(date: .abbreviated, time: .shortened) ?? "").font(.subheadline.bold()); Spacer(); Text(batch.value.reduce(0) { $0 + $1.amount }.money).bold() }
                            Text(batch.value.sorted { $0.amount > $1.amount }.map { "\($0.target) \($0.amount.money)" }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                            Button("Undo", role: .destructive) { undo(batch.value) }.font(.caption.bold())
                        }
                    }
                }
            }
        }
        .numberPadDone().navigationTitle("Assign Net").saveProblem($problem)
        .alert("Some of it stays assigned", isPresented: Binding(get: { stillAssigned != nil }, set: { if !$0 { stillAssigned = nil } })) { Button("OK") {} } message: { Text(stillAssigned ?? "") }
        .task { _ = FinanceSettings.current(in: context) }
    }

    private func assign(_ lines: [AllocationLine], amounts: [Double]) {
        let batch = UUID()
        for (line, value) in zip(lines, amounts) where value > 0.005 {
            let cents = (value * 100).rounded() / 100
            context.insert(NetAllocation(batchID: batch, date: .now, monthStart: monthStart, target: line.name, kind: line.kind.rawValue, amount: cents))
            switch line.kind {
            case .fund, .extra: addToFundOrGoal(line.name, amount: cents, categories: categories, goals: goals)
            default: break   // the tax reserve is worked out from these records
            }
        }
        problem = BudgetEditor.saveProblem(context)
        if problem == nil { overrides = [:] }
    }

    private func undo(_ batch: [NetAllocation]) {
        let spent = BudgetEditor.undo(batch, in: context)
        overrides = [:]
        problem = BudgetEditor.saveProblem(context)
        guard problem == nil, !spent.isEmpty else { return }
        let list = spent.sorted { $0.key < $1.key }.map { "\($0.value.moneyExact) in \($0.key)" }.formatted(.list(type: .and))
        stillAssigned = "\(list) stays assigned, because the balance there is lower than what was put in: it looks spent. If it’s still there, correct the balance first, then undo again."
    }
}

// MARK: - Steady paycheck

struct SteadyPaycheckView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Transaction.date, order: .reverse) private var transactions: [Transaction]
    @Query private var categories: [BudgetCategory]
    @Query private var bookedJobs: [BookedJob]
    @Query private var settingsList: [FinanceSettings]
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var lineChanges: [LineChange]
    @Query private var trips: [MileageTrip]

    var body: some View {
        let _ = lineChanges.count     // a deleted line's plan may arrive from iCloud after the deletion
        Form {
            if let settings = FinanceSettings.pick(settingsList) { SteadyPaycheckForm(settings: settings, facts: MoneyFacts(transactions: transactions, categories: categories, bookedJobs: bookedJobs, allocations: allocations, taxPayments: taxPayments, trips: trips, settings: settings)) }
        }
        .numberPadDone().navigationTitle("Steady paycheck")
        .task { _ = FinanceSettings.current(in: context) }
    }
}

private struct SteadyPaycheckForm: View {
    @Environment(\.modelContext) private var context
    @Bindable var settings: FinanceSettings
    let facts: MoneyFacts

    var body: some View {
        let plan = SteadyPaycheck.plan(entries: facts.entries, chosenPaycheck: settings.monthlyPaycheck, buffer: settings.incomeBuffer, plannedMonthly: facts.planned, forecast: facts.forecast, now: .now)
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("YOUR MONTHLY PAYCHECK").font(.caption.bold()).foregroundStyle(.secondary)
                Text(plan.paycheck.money).font(.system(size: 40, weight: .bold, design: .rounded))
                Text(plan.monthsOfHistory == 0 ? "Record a few months of Net transfers and Stabilis will suggest an amount."
                     : "Your Net averaged \(plan.averageMonthlyNet.money) a month over the last \(plan.monthsOfHistory) month\(plan.monthsOfHistory == 1 ? "" : "s") (lowest \(plan.lowestMonthNet.money)).")
                    .font(.subheadline).foregroundStyle(.secondary)
            }.padding(.vertical, 4)
            if plan.monthsOfHistory > 0, plan.monthsOfHistory < 3 { Label("Based on little history; treat it as a starting point.", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary) }
        }
        Section {
            LabeledContent("Suggested", value: plan.suggestedPaycheck.money)
            MoneyField(title: "My paycheck", value: $settings.monthlyPaycheck)
            LabeledContent("Monthly plan", value: plan.plannedMonthly.money)
            Label(plan.coversPlan ? "This paycheck covers your plan." : "Your plan needs \((plan.plannedMonthly - plan.paycheck).money) more a month than this paycheck. Trim the plan or raise the paycheck if the buffer allows.",
                  systemImage: plan.coversPlan ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.subheadline).foregroundStyle(plan.coversPlan ? Color.green : Color.marginCoral)
            if facts.usualTaxFromGross >= 1 { Text("The plan includes taxes. Over the last year about \(facts.usualTaxFromGross.money) a month of that came from Gross instead, set aside as jobs paid.").font(.caption).foregroundStyle(.secondary) }
        } header: { Text("Paycheck") } footer: { Text("Set 0 to use the suggestion: your average monthly Net over the last year, rounded down to $50. A suggested paycheck only counts as money you have once your buffer could pay it. Type an amount to count it now, or to keep counting it once you’ve moved it out of the buffer.") }
        Section {
            MoneyField(title: "In the buffer today", value: $settings.incomeBuffer)
            if let runway = plan.runwayMonths { LabeledContent("Runway with no new work", value: "\(runway.formatted(.number.precision(.fractionLength(1)))) months") }
        } header: { Text("Income buffer") } footer: { Text("The savings account every Net transfer lands in. Update it when you check your balance.") }
        if !plan.projection.isEmpty {
            Section {
                ForEach(plan.projection) { month in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(month.monthStart.formatted(.dateTime.month(.wide).year())).font(.subheadline.bold())
                            Text(month.paycheckOut == 0 ? "This month’s paycheck is already taken" : "After a \(month.paycheckOut.money) paycheck").font(.caption).foregroundStyle(.secondary)
                            if month.bookedIn > 0.005 { Text("Booked, not received yet: \(month.bookedIn.money)").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if month.endBalance >= -0.005 { Text(month.endBalance.money).bold() } else { Text("needs \((-month.endBalance).money)").font(.subheadline).foregroundStyle(.secondary) }
                    }.accessibilityElement(children: .combine)
                }
                if plan.firstEmptyMonth != nil {
                    Text(plan.coveredThrough.map { "What’s in the buffer pays you through \($0.formatted(.dateTime.month(.wide).year()))." } ?? "The buffer doesn’t cover a paycheck yet.").font(.subheadline.bold())
                }
                if let last = plan.projection.last, last.endBalanceIfPaid > last.endBalance + 0.005 {
                    Text("If everything booked pays on time, \(last.endBalanceIfPaid >= -0.005 ? "there’d be \(last.endBalanceIfPaid.money) left" : "it would still need \((-last.endBalanceIfPaid).money)") by the end of \(last.monthStart.formatted(.dateTime.month(.wide))).").font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text("Buffer, month by month") } footer: { Text("Counts only what’s in the buffer today. Booked jobs are listed but not added until they pay.") }
        }
        Section("How it works") {
            Text("1. Every Net transfer goes into the buffer, not your spending account.\n2. On the 1st, move \(plan.paycheck.money) from the buffer to spending.\n3. Big months refill the buffer; slow months draw on it. Your budget sees the same income every month.").font(.subheadline)
        }
    }
}
