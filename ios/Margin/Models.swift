import Foundation
import SwiftData

// Every stored property has a default value: SwiftData requires that to sync through CloudKit.

@Model final class Transaction {
    var id: UUID = UUID()
    var title: String = ""
    var amount: Double = 0
    var date: Date = Date.now
    var category: String = ""
    var isIncome: Bool = false
    var isEssential: Bool = true
    var workHours: Double?
    var splitCategory: String?
    var splitAmount: Double?
    var externalID: String?
    var externalAccountID: String?
    /// The bank's own description of an imported entry, kept so a category correction is learned under the name the
    /// next import will carry, however the entry was renamed.
    var externalName: String?
    var isPending: Bool = false
    /// `business` for company activity and `personal` for household activity.
    var ledgerScope: String = "personal"
    /// Intervention receipts are `gross`; transfers into the personal account are `net`.
    var incomeKind: String?
    /// Links a job's Gross receipt, its personal transfers, and the business expenses spent on it.
    var jobID: UUID?
    /// What part of the amount belongs to other categories (`PurchaseSplit`); nil when it's all in `category`.
    /// (`splitCategory` and `splitAmount` above were never used and stay only because removing a synced field isn't safe.)
    var splitsJSON: String?

    init(title: String, amount: Double, date: Date = .now, category: String, isIncome: Bool = false,
         isEssential: Bool = true, ledgerScope: String = "personal", incomeKind: String? = nil,
         jobID: UUID? = nil) {
        self.id = UUID(); self.title = title; self.amount = amount; self.date = Calendar.books.entryDate(for: date)
        self.category = category; self.isIncome = isIncome; self.isEssential = isEssential
        self.splitCategory = nil; self.splitAmount = nil
        self.externalID = nil; self.externalAccountID = nil; self.isPending = false
        self.ledgerScope = ledgerScope; self.incomeKind = incomeKind; self.jobID = jobID
    }
}

@Model final class BudgetCategory {
    var id: UUID = UUID()
    var name: String = ""
    var icon: String = "circle"
    var monthlyLimit: Double = 0
    var colorHex: String = "264653"
    var isFlexible: Bool = true
    var groupName: String = "Everyday"
    var dueDay: Int?
    var isFund: Bool = false
    var fundBalance: Double = 0
    /// The balance was last typed knowing about purchases before this moment. Nil if it never was (or by an older version).
    var fundBalanceDate: Date?
    /// How much of its recorded purchases the fund itself paid, by month ("2026-11"): what the balance was lowered by for them.
    var fundPaidJSON: String?
    var fundTarget: Double = 0
    var fundTargetDate: Date?
    /// Records that existed before this field get `distantPast`, so they win de-duplication.
    var createdAt: Date = Date.distantPast
    /// Place in the plan (`PlanOrder`); 0 on every line until the person first changes the order.
    var sortOrder: Int = 0
    /// Added by the person (or the debt planner) rather than by the starter budget.
    var addedByHand: Bool = false
    /// Can be trimmed in a lean month, in this order.
    var canWait: Bool = false
    var waitOrder: Int = 0
    /// While trimmed for a lean stretch: the amount before, the amount it was trimmed to, and the last month of it ("2027-02").
    var leanOriginalLimit: Double?
    var leanTrimmedLimit: Double?
    var leanUntilMonthKey: String = ""
    /// What the line planned in months before it was edited (`PlanLine.past`).
    var pastPlansJSON: String?

    init(name: String, icon: String, monthlyLimit: Double, colorHex: String, isFlexible: Bool = true,
         groupName: String = "Everyday", dueDay: Int? = nil, isFund: Bool = false,
         fundBalance: Double = 0, fundTarget: Double = 0, fundTargetDate: Date? = nil) {
        self.id = UUID(); self.name = name; self.icon = icon; self.monthlyLimit = monthlyLimit
        self.colorHex = colorHex; self.isFlexible = isFlexible
        self.groupName = groupName; self.dueDay = dueDay; self.isFund = isFund
        self.fundBalance = fundBalance; self.fundTarget = fundTarget; self.fundTargetDate = fundTargetDate
        self.createdAt = .now
    }
}

@Model final class Paycheck {
    var id: UUID = UUID()
    var name: String = ""
    var amount: Double = 0
    var payDate: Date = Date.now
    var assignedCategoryNames: [String] = []

    init(name: String, amount: Double, payDate: Date, assignedCategoryNames: [String] = []) {
        self.id = UUID(); self.name = name; self.amount = amount; self.payDate = payDate
        self.assignedCategoryNames = assignedCategoryNames
    }
}

@Model final class SavingsGoal {
    var id: UUID = UUID()
    var name: String = ""
    var target: Double = 0
    var saved: Double = 0
    var targetDate: Date = Date.now
    var icon: String = "sparkles"
    var createdAt: Date = Date.distantPast
    var addedByHand: Bool = false

    init(name: String, target: Double, saved: Double = 0, targetDate: Date, icon: String = "sparkles") {
        self.id = UUID(); self.name = name; self.target = target; self.saved = saved
        self.targetDate = targetDate; self.icon = icon; self.createdAt = .now
    }
}

@Model final class PauseItem {
    var id: UUID = UUID()
    var title: String = ""
    var amount: Double = 0
    var addedAt: Date = Date.now
    /// The category it would be bought under, if one was chosen.
    var category: String?
    /// A `PausePolicy.Status`.
    var status: String = "waiting"
    var decidedAt: Date?

    init(title: String, amount: Double, category: String? = nil) {
        self.id = UUID(); self.title = title; self.amount = amount; self.addedAt = .now; self.category = category
    }
}

/// A drive for work, for the standard mileage deduction. Never a transaction: no money moves.
@Model final class MileageTrip {
    var id: UUID = UUID()
    var date: Date = Date.now
    /// The whole distance, there and back when `isRoundTrip`.
    var miles: Double = 0
    var isRoundTrip: Bool = false
    var purpose: String = ""
    var destination: String = ""
    /// A paid job's id or, until it pays, a booking's own id.
    var jobID: UUID?
    var createdAt: Date = Date.distantPast

    init(date: Date, miles: Double, isRoundTrip: Bool, purpose: String, destination: String, jobID: UUID?) {
        self.id = UUID(); self.date = Calendar.books.entryDate(for: date); self.miles = miles; self.isRoundTrip = isRoundTrip
        self.purpose = purpose; self.destination = destination; self.jobID = jobID; self.createdAt = .now
    }
}

extension Array where Element == MileageTrip {
    /// For the money logic, with trips logged for a booking moved to its job once it has paid.
    func entries(bookings: [BookedJob]) -> [MileageEntry] {
        MileageLog.resolve(map { MileageEntry(id: $0.id, date: $0.date, miles: $0.miles, purpose: $0.purpose, jobID: $0.jobID) },
                           paidJobs: Dictionary(bookings.compactMap { b in b.paidJobID.map { (b.id, $0) } }, uniquingKeysWith: { a, _ in a }))
    }
}

/// A budget line or goal that was renamed or deleted (see `LineChangeInfo`). One record per change, so changes made on two
/// devices never overwrite each other.
@Model final class LineChange {
    var id: UUID = UUID()
    /// `line`, `goal`, or, not changes to a name, `month` (a checkpoint) and `entries` (deleted from the month in `fromName`).
    var kind: String = "line"
    var fromName: String = ""
    var toName: String?
    var removed: Bool = false
    var changedAt: Date = Date.distantPast
    /// What a deleted line planned while it was there (`PlanLine.past`).
    var pastPlansJSON: String?
    /// Which of its purchases in those months are under another line now (`DeletedLine.moved`). For kind `entries`: a 1 for each, by line.
    var movedEntriesJSON: String?
    /// For kind `month`: how the month in `fromName` ("2026-12") had begun when the plan was edited in it (`NetCarry.Checkpoint`).
    var checkpointJSON: String?

    init(kind: LineChangeInfo.Kind, from: String, to: String?, removed: Bool) {
        self.id = UUID(); self.kind = kind.rawValue; self.fromName = from; self.toName = to; self.removed = removed; self.changedAt = .now
    }
    var info: LineChangeInfo { LineChangeInfo(kind: LineChangeInfo.Kind(rawValue: kind) ?? .line, from: fromName, to: toName, removed: removed, at: changedAt) }
}

extension LineChange {
    var checkpoint: NetCarry.Checkpoint? {
        get { checkpointJSON.flatMap { try? JSONDecoder().decode(NetCarry.Checkpoint.self, from: Data($0.utf8)) } }
        set { checkpointJSON = newValue.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) } }
    }
    var movedEntries: [String: [Double]] {
        get { movedEntriesJSON.flatMap { try? JSONDecoder().decode([String: [Double]].self, from: Data($0.utf8)) } ?? [:] }
        set { movedEntriesJSON = newValue.isEmpty ? nil : (try? JSONEncoder().encode(newValue)).map { String(decoding: $0, as: UTF8.self) } }
    }
}

extension Array where Element == LineChange {
    /// Of the records of one name's deletion (two devices may each have made one), the one its plan is read from: where its entries
    /// moved, if either moved them.
    var planned: LineChange? {
        let known = filter { $0.kind == LineChangeInfo.Kind.line.rawValue && $0.removed && $0.pastPlansJSON != nil }.sorted { $0.changedAt < $1.changedAt }
        return known.last { $0.toName != nil } ?? known.last
    }
    /// Lines deleted since, for the months they were in.
    func deletedLines() -> [DeletedLine] {
        let history = history()
        return Dictionary(grouping: self) { $0.fromName.lowercased() }.values.compactMap(\.planned).map {
            DeletedLine(line: PlanLine(name: $0.fromName, monthlyLimit: 0, isFlexible: false, past: [PastPlan](stored: $0.pastPlansJSON)), entriesNow: history.entriesNow(after: $0.info), moved: $0.movedEntries)
        }.sorted { $0.line.name < $1.line.name }
    }
    /// The checkpoint of each month. An edit replaces those it knows of, so if there are two, neither device had heard of the other's, and both
    /// count, in the order they were made. Not one made on a device that didn't have most of the entries yet.
    var checkpoints: [NetCarry.Checkpoint] {
        let known = filter { $0.kind == LineChangeInfo.Kind.month.rawValue }.sorted { ($0.changedAt, $0.id.uuidString) < ($1.changedAt, $1.id.uuidString) }.compactMap(\.checkpoint)
        let whole = known.filter { point in !known.contains { other in other.month <= point.month && other.isFarShort(point.totals ?? .init(), deleted: point.deleted) } }
        return Dictionary(whole.map { ($0.month, $0) }, uniquingKeysWith: { $0.adding($1) }).values.sorted { $0.month < $1.month }
    }
    /// How many entries were deleted from each month, by line (`NetCarry.Records.deleted`).
    var deletedEntries: [String: [String: Int]] {
        filter { $0.kind == LineChangeInfo.Kind.entries.rawValue }.reduce(into: [:]) { $0[$1.fromName, default: [:]].merge($1.movedEntries.mapValues(\.count), uniquingKeysWith: +) }
    }
    /// What became of a fund that isn't one any more.
    func potEnds(lines: [PlanLine], goals: [String]) -> (String) -> PotEnd {
        let history = history(), live = Set(lines.map(\.name))
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        return { name in
            if !lines.contains(where: { $0.isFund && same($0.name, name) }), goals.contains(where: { same($0, name) }) { return .kept }
            guard let now = history.potNow(for: name, live: live) else { return .free }
            if let fund = lines.first(where: { $0.isFund && same($0.name, now) }) { return .pot(fund.name) }
            return history.current(name, renamesOnly: true) != nil && goals.contains { same($0, now) } ? .kept : .free
        }
    }
    func history(_ kind: LineChangeInfo.Kind = .line) -> LineHistory { LineHistory(map(\.info), kind: kind) }
}

/// An intervention that's booked but hasn't paid yet. The forecast lists it, without counting it, until it is
/// marked paid (which records the real Gross receipt) or cancelled.
@Model final class BookedJob {
    var id: UUID = UUID()
    var title: String = ""
    var expectedGross: Double = 0
    var expectedNet: Double = 0
    var expectedDate: Date = Date.now
    /// `booked`, `paid` (Gross or Net recorded), `settled` (paid and done transferring), or `cancelled`.
    var status: String = "booked"
    /// The jobID of the Gross receipt recorded when it paid.
    var paidJobID: UUID?
    var createdAt: Date = Date.now
    /// Recorded payments the person said are not this booking, so they stop being suggested.
    var ignoredPaymentIDs: [UUID] = []

    init(title: String, expectedGross: Double, expectedNet: Double, expectedDate: Date) {
        self.id = UUID(); self.title = title; self.expectedGross = expectedGross; self.expectedNet = expectedNet
        self.expectedDate = Calendar.books.entryDate(for: expectedDate); self.status = "booked"; self.paidJobID = nil; self.createdAt = .now
    }

    var isOpen: Bool { status == "booked" }
    var info: BookedJobInfo { BookedJobInfo(id: id, title: title, expectedDate: expectedDate, expectedGross: expectedGross, expectedNet: expectedNet, ignoredPaymentIDs: Set(ignoredPaymentIDs), bookedAt: createdAt) }

    /// Work still on its way, for showing beside received money: payments already recorded some other way
    /// (Add, a bank import) are matched and excluded so they aren't counted twice.
    static func expectedIncome(_ jobs: [BookedJob], entries: [LedgerEntry]) -> [BookedJobInfo] {
        CashFlowForecast.expectedNet(open: jobs.filter(\.isOpen).map(\.info),
                                     paid: jobs.filter { $0.status == "paid" }.compactMap { job in job.paidJobID.map { (job.info, $0) } },
                                     entries: entries, alsoClaimed: Set(jobs.compactMap(\.paidJobID)))
    }
}

extension Array where Element == Transaction {
    func posted(inMonthThrough day: Date, calendar: Calendar = .books) -> [Transaction] {
        let period = calendar.startOfMonth(for: day)..<calendar.endOfDay(for: day)
        return filter { period.contains($0.date) }
    }
}

extension Array where Element == Transaction {
    /// For everything that adds up by category: a split purchase is one entry per category.
    var ledgerEntries: [LedgerEntry] { flatMap(\.splitEntries).matchingRefunds() }
}

extension Array where Element == BudgetCategory {
    /// In the person's own order (alphabetical until they change it).
    var inPlanOrder: [BudgetCategory] {
        let byID = Dictionary(map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return PlanOrder.sorted(map(\.place)).compactMap { byID[$0.id] }
    }
}

extension BudgetCategory {
    var place: LinePlace { LinePlace(id: id, name: name, group: groupName, order: sortOrder) }
}

extension Array where Element == SavingsGoal {
    var oldestFirst: [SavingsGoal] { sorted { ($0.createdAt, $0.name, $0.id.uuidString) < ($1.createdAt, $1.name, $1.id.uuidString) } }
    /// The Peace Number, under whatever name it has now; otherwise the oldest goal.
    func main(_ history: LineHistory) -> SavingsGoal? {
        let name = history.current(StarterBudget.goalName, renamesOnly: true)
        return first { goal in name.map { goal.name.caseInsensitiveCompare($0) == .orderedSame } ?? false }
            ?? oldestFirst.first { $0.name.localizedCaseInsensitiveContains("peace") } ?? oldestFirst.first
    }
}

extension Transaction {
    /// The purchase by category, its own category first; one part when it isn't split.
    var splitParts: [SplitPart] { PurchaseSplit.parts(amount: amount, category: category, stored: splitsJSON, scope: ledgerScope) }
    var splitEntries: [LedgerEntry] { ledgerEntry.split(splitsJSON) }
    var isSplit: Bool { !isIncome && splitsJSON != nil && splitParts.count > 1 }

    /// The entry as a whole, its full amount in its own category: for balances, statements and jobs. Anything that adds
    /// up by category uses `ledgerEntries` instead.
    var ledgerEntry: LedgerEntry {
        LedgerEntry(date: date, amount: amount, category: category, isIncome: isIncome, ledgerScope: ledgerScope, incomeKind: incomeKind, jobID: jobID, title: title)
    }
}

extension BudgetCategory {
    var planLine: PlanLine { PlanLine(name: name, monthlyLimit: monthlyLimit, isFlexible: isFlexible, dueDay: dueDay, isFund: isFund, past: [PastPlan](stored: pastPlansJSON)) }
}

extension [PastPlan] {
    init(stored: String?) { self = stored.flatMap { try? JSONDecoder().decode([PastPlan].self, from: Data($0.utf8)) } ?? [] }
    var stored: String? { isEmpty ? nil : (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } }
}

/// Categories offered for the business ledger. Personal categories come from the user's budget.
let businessCategoryNames = ["Travel", "Lodging", "Meals", "Contractor", "Marketing", "Insurance", "Professional fees", "Other business"]

extension Transaction {
    /// Personal transfers recorded against an intervention's gross receipt (there can be several).
    func netTransfers(in transactions: [Transaction]) -> [Transaction] {
        guard incomeKind == "gross", let jobID else { return [] }
        return transactions.filter { $0.isIncome && $0.incomeKind == "net" && $0.jobID == jobID }.sorted { $0.date < $1.date }
    }
}

/// The budget a new Margin starts with. Only categories and a reserve goal, never sample transactions:
/// with iCloud sync, sample entries would land in the real ledger on every device.
enum StarterBudget {
    static let seededKey = "margin.seeded"
    static let goalName = "Peace Number"
    static let lineNames: Set<String> = ["Giving", "Peace Number", "Car repairs", "Mortgage", "Utilities", "Groceries", "Dining out", "Fuel", "Car insurance", "Personal", "Fun money", "Health", "Tax reserve"]

    static func insert(into context: ModelContext) {
        // Changes without any lines mean the person's own budget is still syncing: leave out what they renamed or deleted.
        let changes = (try? context.fetch(FetchDescriptor<LineChange>())) ?? []
        let lines = changes.history(), goals = changes.history(.goal)
        let targetDate = Calendar.books.date(byAdding: .month, value: 8, to: .now)
        let seedCategories = [
            BudgetCategory(name: "Giving", icon: "heart", monthlyLimit: 300, colorHex: "72BFA0", isFlexible: false, groupName: "Giving"),
            BudgetCategory(name: "Peace Number", icon: "shield.fill", monthlyLimit: 1050, colorHex: "72BFA0", isFlexible: false, groupName: "Saving & Funds", isFund: true, fundTarget: 25000, fundTargetDate: targetDate),
            BudgetCategory(name: "Car repairs", icon: "wrench.fill", monthlyLimit: 150, colorHex: "5F8FA3", isFlexible: false, groupName: "Saving & Funds", isFund: true, fundTarget: 1800, fundTargetDate: Calendar.books.date(byAdding: .month, value: 10, to: .now)),
            BudgetCategory(name: "Mortgage", icon: "house.fill", monthlyLimit: 2650, colorHex: "264653", isFlexible: false, groupName: "Housing", dueDay: 3),
            BudgetCategory(name: "Utilities", icon: "bolt.fill", monthlyLimit: 450, colorHex: "264653", isFlexible: false, groupName: "Housing", dueDay: 12),
            BudgetCategory(name: "Groceries", icon: "cart.fill", monthlyLimit: 700, colorHex: "E9C46A", groupName: "Food"),
            BudgetCategory(name: "Dining out", icon: "fork.knife", monthlyLimit: 200, colorHex: "E9C46A", groupName: "Food"),
            BudgetCategory(name: "Fuel", icon: "fuelpump.fill", monthlyLimit: 300, colorHex: "2A9D8F", groupName: "Transportation"),
            BudgetCategory(name: "Car insurance", icon: "car.fill", monthlyLimit: 250, colorHex: "2A9D8F", isFlexible: false, groupName: "Transportation", dueDay: 18),
            BudgetCategory(name: "Personal", icon: "person.fill", monthlyLimit: 350, colorHex: "F4A261", groupName: "Personal & Life"),
            BudgetCategory(name: "Fun money", icon: "sparkles", monthlyLimit: 300, colorHex: "E76F51", groupName: "Personal & Life"),
            BudgetCategory(name: "Health", icon: "cross.case.fill", monthlyLimit: 450, colorHex: "6D597A", isFlexible: false, groupName: "Personal & Life"),
            BudgetCategory(name: "Tax reserve", icon: "percent", monthlyLimit: 850, colorHex: "6D597A", isFlexible: false, groupName: "Taxes", dueDay: 25)
        ]
        // Every starter line can legitimately already be renamed or deleted (a fully customized budget still syncing
        // down); inserting nothing is then correct, not a reason to fall back to the untouched set.
        seedCategories.filter { lines.change(of: $0.name) == nil }.forEach(context.insert)
        // Same target date as the Peace Number fund above: the goal and the fund are one pot of money.
        if goals.change(of: goalName) == nil {
            context.insert(SavingsGoal(name: goalName, target: 25000, saved: 0, targetDate: targetDate ?? .now, icon: "shield.fill"))
        }
        UserDefaults.standard.set(true, forKey: seededKey)
        try? context.save()
    }
}

// MARK: - Money tools (steady paycheck, taxes, assigning Net, debt payoff, net worth)

/// Preferences for the money tools. One record; if iCloud delivers another device's copy, the oldest wins.
@Model final class FinanceSettings {
    var id: UUID = UUID()
    var createdAt: Date = Date.distantPast
    /// Steady paycheck: the monthly amount (0 = use the suggestion) and what's in the income buffer today.
    var monthlyPaycheck: Double = 0
    var incomeBuffer: Double = 0
    /// Estimated taxes.
    var filingStatus: String = FilingStatus.single.rawValue
    var stateTaxRate: Double = 0
    var otherIncome: Double = 0
    var ownWages: Double = 0
    var withholding: Double = 0
    var priorYearTax: Double = 0
    var priorYearHighIncome: Bool = false
    /// The tax year those two are for (0: typed before this was kept, for 2025).
    var priorTaxYear: Int = 0
    var includeQBI: Bool = false
    var taxLineName: String = "Tax reserve"
    /// Correction to the tax reserve, which is otherwise worked out from records (Net assigned to taxes minus what
    /// payments took out), so undoing or deleting either can never leave it wrong.
    var taxReserveAdjustment: Double = 0
    /// Debt payoff.
    var debtStrategy: String = PayoffStrategy.snowball.rawValue
    var extraDebtPayment: Double = 0
    /// The payoff order, fixed when the strategy was chosen or a debt was added or removed, so paying debts down
    /// (which changes balances and interest) never reshuffles which one comes first. `debtOrderKey` says what it's for.
    var debtOrderIDs: [String] = []
    var debtOrderKey: String = ""
    /// The person has set (or been given) their own order, so switching back to it keeps it.
    var hasCustomDebtOrder: Bool = false
    /// Assigning Net: where money goes once the plan is covered (a fund or goal name; empty = leave it unassigned).
    var surplusTarget: String = ""
    /// The last month ("2026-09") whose leftover flexible money was offered for a fund.
    var lastRolloverMonthKey: String = ""
    /// Merchants the person said aren't recurring.
    var ignoredRecurringKeys: [String] = []
    /// Reminders (local notifications), each off until the person turns it on.
    var remindBills: Bool = false
    var remindNet: Bool = false
    var remindTaxes: Bool = false
    var remindWeekly: Bool = false
    /// Job payments dated before this aren't offered a tax set-aside on Today (they predate the feature, and their tax
    /// may already be in the reserve); the job card in Plan › Income still offers one.
    var taxSetAsideSince: Date?
    /// The first day that counts ("2027-01-01"), saved with the first starting balance; empty until then (`TrackingStart.day`).
    var trackingStart: String = ""
    /// Which connected accounts are Business and which Personal, for every device (`BankScopes`).
    var bankScopes: String = ""

    init() { self.id = UUID(); self.createdAt = .now }

    var taxProfile: TaxProfile {
        TaxProfile(filingStatus: FilingStatus(rawValue: filingStatus) ?? .single, stateRate: stateTaxRate, otherIncome: otherIncome, ownWages: ownWages, withholding: withholding,
                   priorYearTax: priorYearTax, priorYearHighIncome: priorYearHighIncome, includeQBI: includeQBI)
    }
    /// For planning one tax year: last year's figures only if they're for the year before it.
    func taxProfile(for year: Int) -> TaxProfile {
        var profile = taxProfile
        if !EstimatedTax.priorTaxApplies(entered: priorTaxYear, plannerYear: year) { profile.priorYearTax = 0; profile.priorYearHighIncome = false }
        return profile
    }
    /// Typing either figure is about the year before `year`; whatever was there for another year goes.
    func setPrior(tax: Double? = nil, highIncome: Bool? = nil, for year: Int) {
        let known = taxProfile(for: year)
        priorYearTax = tax ?? known.priorYearTax; priorYearHighIncome = highIncome ?? known.priorYearHighIncome; priorTaxYear = year - 1
    }
    var strategy: PayoffStrategy { PayoffStrategy(rawValue: debtStrategy) ?? .snowball }

    /// The record in use: the oldest (ties by id), so every device agrees.
    static func pick(_ all: [FinanceSettings]) -> FinanceSettings? {
        all.min { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }
    /// Folds a duplicate (another device's copy) into this record: anything this one still has at its default is
    /// taken from the other, and ignored merchants are combined.
    func absorb(_ other: FinanceSettings) {
        if monthlyPaycheck == 0 { monthlyPaycheck = other.monthlyPaycheck }
        if incomeBuffer == 0 { incomeBuffer = other.incomeBuffer }
        if filingStatus == FilingStatus.single.rawValue { filingStatus = other.filingStatus }
        if stateTaxRate == 0 { stateTaxRate = other.stateTaxRate }
        if otherIncome == 0 { otherIncome = other.otherIncome }
        if ownWages == 0 { ownWages = other.ownWages }
        if withholding == 0 { withholding = other.withholding }
        // The later year's figures, as one: an amount and whether it was a high-income year belong together.
        // For the same year, whichever has the amount; if only one of them says high income, it was one.
        let (mine, theirs) = (EstimatedTax.priorTaxYear(entered: priorTaxYear), EstimatedTax.priorTaxYear(entered: other.priorTaxYear))
        if mine == theirs {
            if priorYearTax == 0 { priorYearTax = other.priorYearTax }
            priorYearHighIncome = priorYearHighIncome || other.priorYearHighIncome
            priorTaxYear = max(priorTaxYear, other.priorTaxYear)
        } else if theirs > mine {
            priorYearTax = other.priorYearTax; priorYearHighIncome = other.priorYearHighIncome; priorTaxYear = other.priorTaxYear
        }
        includeQBI = includeQBI || other.includeQBI
        if taxLineName == "Tax reserve" { taxLineName = other.taxLineName }
        if taxReserveAdjustment == 0 { taxReserveAdjustment = other.taxReserveAdjustment }
        if debtStrategy == PayoffStrategy.snowball.rawValue { debtStrategy = other.debtStrategy }
        if extraDebtPayment == 0 { extraDebtPayment = other.extraDebtPayment }
        if debtOrderKey.isEmpty { debtOrderKey = other.debtOrderKey; debtOrderIDs = other.debtOrderIDs }
        hasCustomDebtOrder = hasCustomDebtOrder || other.hasCustomDebtOrder
        if surplusTarget.isEmpty { surplusTarget = other.surplusTarget }
        lastRolloverMonthKey = max(lastRolloverMonthKey, other.lastRolloverMonthKey)
        ignoredRecurringKeys = Array(Set(ignoredRecurringKeys + other.ignoredRecurringKeys)).sorted()
        remindBills = remindBills || other.remindBills; remindNet = remindNet || other.remindNet; remindTaxes = remindTaxes || other.remindTaxes
        remindWeekly = remindWeekly || other.remindWeekly
        bankScopes = BankScopes.merged(bankScopes, under: other.bankScopes)
        if trackingStart.isEmpty || (!other.trackingStart.isEmpty && other.trackingStart < trackingStart) { trackingStart = other.trackingStart }
        if let theirs = other.taxSetAsideSince { taxSetAsideSince = min(taxSetAsideSince ?? theirs, theirs) }
    }

    /// The record in use, created on first need.
    @MainActor static func current(in context: ModelContext) -> FinanceSettings {
        if let existing = pick((try? context.fetch(FetchDescriptor<FinanceSettings>())) ?? []) { return existing }
        let settings = FinanceSettings(); context.insert(settings); try? context.save()
        return settings
    }
}

@Model final class Debt {
    var id: UUID = UUID()
    var name: String = ""
    /// `card`, `loan`, or `other`.
    var kind: String = "card"
    var balance: Double = 0
    var apr: Double = 0
    var minimumPayment: Double = 0
    var customRank: Int = 0
    /// A connected bank account whose balance this debt follows.
    var linkedAccountID: String?
    var createdAt: Date = Date.distantPast
    /// Payments recorded in the month `paidMonthKey` ("2026-10"), so the plan doesn't ask for them again.
    var paidMonthKey: String = ""
    var paidThisMonth: Double = 0

    init(name: String, kind: String = "card", balance: Double, apr: Double, minimumPayment: Double, customRank: Int = 0, linkedAccountID: String? = nil) {
        self.id = UUID(); self.name = name; self.kind = kind; self.balance = balance; self.apr = apr
        self.minimumPayment = minimumPayment; self.customRank = customRank; self.linkedAccountID = linkedAccountID; self.createdAt = .now
    }
    var info: DebtInfo {
        DebtInfo(id: id, name: name, balance: balance, apr: apr, minimumPayment: minimumPayment, customRank: customRank,
                 paidThisMonth: paidMonthKey == Calendar.books.monthKey(for: .now) ? paidThisMonth : 0)
    }
    /// Records a payment made on `date`: it lowers the balance and, if it's this month's, counts toward this month.
    func recordPayment(_ amount: Double, on date: Date, now: Date = .now) {
        countTowardMonth(amount, on: date, now: now)
        balance = max(0, ((balance - amount) * 100).rounded() / 100)
    }
    /// A payment on a bank-linked debt, whose balance comes from the bank: counts toward this month only.
    func countTowardMonth(_ amount: Double, on date: Date, now: Date = .now) {
        let calendar = Calendar.books
        (paidMonthKey, paidThisMonth) = DebtPayoff.tally(month: paidMonthKey, paid: paidThisMonth, adding: amount,
                                                         paymentMonth: calendar.monthKey(for: date), currentMonth: calendar.monthKey(for: now))
    }
}

/// What a connected account held when tracking began.
@Model final class OpeningBalance {
    var id: UUID = UUID()
    var accountID: String = ""
    var name: String = ""
    var institution: String = ""
    var mask: String = ""
    /// Plaid's: `depository`, `credit`, `loan`, `investment`…
    var type: String = ""
    /// For a card or loan, what was owed.
    var balance: Double = 0
    /// The day it's for ("2027-01-01"): later than the start if the bank's history doesn't reach back that far.
    var dayKey: String = ""
    var recordedAt: Date = Date.distantPast
    /// Typed by the person, so the app leaves it alone.
    var isEdited: Bool = false
    /// The person counts it toward the first month: money to use, or a card to pay off from it.
    var isCounted: Bool = false

    init(account: BankAccountDTO, institution: String, balance: Double, dayKey: String, now: Date = .now) {
        id = UUID(); accountID = account.id; name = account.name; self.institution = institution; mask = account.mask; type = account.type
        self.balance = balance; self.dayKey = dayKey; recordedAt = now
    }
    var isDebt: Bool { ["credit", "loan"].contains(type) }
    /// Everyday money, or a card it pays: what can count toward the budget.
    var canCount: Bool { ["depository", "credit"].contains(type) }
}

@Model final class Asset {
    var id: UUID = UUID()
    var name: String = ""
    /// `cash`, `investment`, `property`, `vehicle`, or `other`.
    var kind: String = "cash"
    var value: Double = 0
    var createdAt: Date = Date.distantPast

    init(name: String, kind: String, value: Double) { self.id = UUID(); self.name = name; self.kind = kind; self.value = value; self.createdAt = .now }
}

/// Net worth as of a month, kept for the trend (one per month; the latest visit to Net worth updates it).
@Model final class NetWorthSnapshot {
    var id: UUID = UUID()
    var monthStart: Date = Date.distantPast
    /// "2026-10", the month in every time zone (`monthStart` is only for sorting; show `month`).
    var monthKey: String = ""
    var assets: Double = 0
    var debts: Double = 0
    var updatedAt: Date = Date.distantPast

    init(monthStart: Date, assets: Double, debts: Double) {
        self.id = UUID(); self.monthStart = monthStart; self.monthKey = Calendar.books.monthKey(for: monthStart)
        self.assets = assets; self.debts = debts; self.updatedAt = .now
    }
    var netWorth: Double { assets - debts }
    var month: Date { Calendar.books.startOfMonth(key: monthKey) ?? monthStart }
}

/// Part of the month's Net assigned to a plan line. One assignment (`batchID`) can be undone as a whole.
@Model final class NetAllocation {
    var id: UUID = UUID()
    var batchID: UUID = UUID()
    var date: Date = Date.now
    var monthStart: Date = Date.distantPast
    /// "2026-10": the month this assignment belongs to, the same in every time zone.
    var monthKey: String = ""
    var target: String = ""
    /// An `AllocationTarget.Kind` raw value, or `rollover` for last month's leftover moved to a fund.
    var kind: String = ""
    var amount: Double = 0
    /// Recorded because the person raised the balance themselves: the money was in it already, so undoing leaves the balance alone.
    var byHand: Bool = false
    /// In a fund only because the line's purchases were paid with it before it was a fund: it never was in the balance.
    var paidOut: Bool = false
    /// Which assignment this was part of until a plan edit moved it, and what to: two devices that made the same edit each have one.
    var movedFrom: String = ""
    var isWhereItMoved: Bool { !movedFrom.isEmpty && movedFrom.hasSuffix("|\(kind)|\(target)") }

    init(batchID: UUID, date: Date, monthStart: Date, target: String, kind: String, amount: Double) {
        self.id = UUID(); self.batchID = batchID; self.date = date; self.monthStart = monthStart; self.monthKey = Calendar.books.monthKey(for: monthStart)
        self.target = target; self.kind = kind; self.amount = amount
    }
    /// Part of this, moved to another line.
    func moved(to target: String, kind: AllocationTarget.Kind, amount: Double) -> NetAllocation {
        let part = NetAllocation(batchID: batchID, date: date, monthStart: monthStart, target: target, kind: kind.rawValue, amount: (amount * 100).rounded() / 100)
        part.movedFrom = "\(id.uuidString)|\(kind.rawValue)|\(target)"; return part
    }
}

/// The tax reserve, from records: Net assigned to taxes and tax set aside from jobs' Gross, minus what tax payments took
/// out of it, plus any correction.
enum TaxReserve {
    static func balance(adjustment: Double, allocations: [NetAllocation], payments: [EstimatedTaxPayment], now: Date = .now) -> Double {
        let end = Calendar.books.endOfDay(for: now)
        let funded = allocations.filter { $0.date < end && AllocationKinds.fundsTaxReserve($0.kind) }.reduce(0) { $0 + $1.amount }
        let used = EstimatedTaxPayment.posted(payments, through: now).reduce(0) { $0 + $1.reserveUsed }
        return adjustment + funded - used
    }
    /// Set aside from jobs paid after `year`: in January, while last year's final payment is still being planned, it's this
    /// year's tax and can't also pay for last year's.
    static func setAside(after year: Int, allocations: [NetAllocation], now: Date = .now) -> Double {
        let end = Calendar.books.endOfDay(for: now)
        return allocations.filter { $0.kind == AllocationKinds.grossTax && $0.date < end && (Int($0.monthKey.prefix(4)) ?? year) > year }.reduce(0) { $0 + $1.amount }
    }
}

@Model final class EstimatedTaxPayment {
    var id: UUID = UUID()
    var date: Date = Date.now
    var amount: Double = 0
    var taxYear: Int = 0
    var isState: Bool = false
    /// How much of it came out of the tax reserve, so deleting the payment puts back exactly that.
    var reserveUsed: Double = 0

    init(date: Date, amount: Double, taxYear: Int, isState: Bool, reserveUsed: Double) {
        self.id = UUID(); self.date = Calendar.books.entryDate(for: date); self.amount = amount; self.taxYear = taxYear; self.isState = isState; self.reserveUsed = reserveUsed
    }
}

/// Moves money into a sinking fund or goal by name. A fund and a goal with the same name (the Peace Number) are one
/// pot, so both move together. Returns false when nothing by that name exists.
@MainActor @discardableResult
func addToFundOrGoal(_ name: String, amount: Double, categories: [BudgetCategory], goals: [SavingsGoal]) -> Bool {
    let matches: (String) -> Bool = { $0.caseInsensitiveCompare(name) == .orderedSame }
    let fund = categories.first { $0.isFund && matches($0.name) }, goal = goals.first { matches($0.name) }
    if let fund { fund.fundBalance = max(0, fund.fundBalance + amount) }
    if let goal { goal.saved = max(0, (fund?.fundBalance ?? goal.saved + amount)) }
    return fund != nil || goal != nil
}

/// "Safeway goes in Groceries": the category last chosen for a merchant in one ledger, applied to the next bank import
/// or typed expense from it. If iCloud delivers duplicates, the newest wins.
@Model final class MerchantRule {
    var id: UUID = UUID()
    var key: String = ""
    var scope: String = "personal"
    var category: String = ""
    var updatedAt: Date = Date.distantPast

    init(key: String, scope: String, category: String) { self.id = UUID(); self.key = key; self.scope = scope; self.category = category; self.updatedAt = .now }
    var info: MerchantRuleInfo { MerchantRuleInfo(key: key, scope: scope, category: category, updatedAt: updatedAt) }

    /// Remembers `category` for this merchant and ledger (nothing for a title with no usable merchant name, or one
    /// that only names a payment method like "CHECK 1001").
    @MainActor static func learn(title: String, scope: String, category: String, rules: [MerchantRule], in context: ModelContext) {
        guard let key = MerchantRules.learnableKey(title), !category.isEmpty else { return }
        let matching = rules.filter { $0.key == key && $0.scope == scope }
        if let newest = matching.max(by: { $0.updatedAt < $1.updatedAt }) {
            if newest.category != category { newest.category = category }
            newest.updatedAt = .now
            matching.filter { $0.id != newest.id }.forEach(context.delete)
        } else {
            context.insert(MerchantRule(key: key, scope: scope, category: category))
        }
    }
}


/// A dated, immutable workbook. A later close creates a separate edition.
@Model final class ClosedMonth {
    var id: UUID = UUID()
    var monthKey: String = ""
    var closedAt: Date = Date.now
    @Attribute(.externalStorage) var workbook: Data = Data()

    init(monthKey: String, closedAt: Date, workbook: Data) {
        self.monthKey = monthKey
        self.closedAt = closedAt
        self.workbook = workbook
    }
}

extension EstimatedTaxPayment {
    static func posted(_ payments: [EstimatedTaxPayment], through day: Date) -> [EstimatedTaxPayment] {
        let end = Calendar.books.endOfDay(for: day)
        return payments.filter { $0.date < end }
    }
}
