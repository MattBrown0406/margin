import SwiftUI
import SwiftData
import UserNotifications

// MARK: - Editing an entry

/// Edits an existing entry. Expenses can change everything; income keeps its kind (Gross or Net), since jobs,
/// bookings, and transfers are linked through it — to change that, delete the entry and add it again.
struct TransactionEditView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    let tx: Transaction
    @Query private var categories: [BudgetCategory]
    @Query private var rules: [MerchantRule]
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var settingsList: [FinanceSettings]
    @Query(sort: \Transaction.date, order: .reverse) private var transactions: [Transaction]
    @State private var title = ""; @State private var amount = ""; @State private var isRefund = false; @State private var date = Date()
    @State private var scope = "personal"; @State private var category = ""; @State private var essential = true; @State private var jobID: UUID?
    /// The job link when the sheet opened: only a link the person changed is written back (iCloud may move it meanwhile).
    @State private var loadedJobID: UUID?
    @State private var loaded = false
    @State private var split = SplitDraft()
    /// What the entry had when the sheet opened, and the split as it was shown.
    @State private var shown: Fields?
    @State private var shownSplit = SplitDraft()
    @State private var problem: String?

    /// The entry as the form shows it.
    struct Fields: Equatable {
        var title: String, amount: String, isRefund: Bool, date: Date, scope: String, category: String, essential: Bool, parts: [SplitPart]
        init(_ tx: Transaction) {
            title = tx.title; amount = String(format: "%.2f", abs(tx.amount)); isRefund = !tx.isIncome && tx.amount < 0; date = tx.date
            scope = tx.ledgerScope; category = tx.category; essential = tx.isEssential; parts = tx.isIncome ? [] : tx.splitParts
        }
    }

    private var personalNames: [String] { categories.inPlanOrder.map(\.name) }
    /// The ledger's categories, plus the entry's own if it no longer exists (so the picker is never empty or invalid).
    private var categoryOptions: [String] {
        let base = scope == "business" ? businessCategoryNames : personalNames
        return scope == tx.ledgerScope && !tx.category.isEmpty && !base.contains(tx.category) ? base + [tx.category] : base
    }
    /// Jobs a business expense can be charged to: recent ones, plus the one it's already charged to.
    private var jobs: [Transaction] {
        let cutoff = Calendar.books.date(byAdding: .day, value: -120, to: .now) ?? .distantPast
        return transactions.filter { $0.isIncome && $0.incomeKind == "gross" && $0.jobID != nil && ($0.date >= cutoff || $0.jobID == tx.jobID) }
    }
    private var value: Double? { Double(moneyInput: amount) }
    /// For an edited Net transfer: how far this month's assignable Net (this month's Net plus what's still here from
    /// earlier months, as Assign Net counts it) would fall below what's already assigned — counting the edit, including
    /// moving the transfer out of this month.
    private var netOverAssigned: Double? {
        guard tx.incomeKind == "net", tx.ledgerScope == "personal", let value else { return nil }
        // The Net transfers as they'd be after saving, run through the same rules Assign Net uses.
        let entries = transactions.filter { $0.id != tx.id }.ledgerEntries, nets = NetAssignment.personalNets(entries) + [(date: date, amount: value)], settings = FinanceSettings.pick(settingsList)
        let carry = NetAssignment.carry(entries: entries, nets: nets, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings)
        let available = NetAssignment.monthNet(nets) + carry.money
            - NetAssignment.spokenFor(entries: entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: settings, carry: carry, now: .now).notAssigned
        let gap = NetAssignment.assignedThisMonth(allocations).reduce(0) { $0 + $1.amount } - available
        return gap > 0.5 ? gap : nil
    }
    private var canSave: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value != nil && (tx.isIncome || (categoryOptions.contains(category) && split.isValid(total: value, main: category))) }

    var body: some View {
        // iCloud de-duplication can remove this copy while the sheet is open; reading it then could crash.
        if tx.modelContext == nil || tx.isDeleted { Color.clear.onAppear { dismiss() } } else { form }
    }
    private var form: some View { NavigationStack { Form {
        Section {
            TextField("Description", text: $title)
            LabeledContent("Amount") { TextField("0", text: $amount).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
            if !tx.isIncome { Toggle("Refund (money back)", isOn: $isRefund) }
            DatePicker("Date", selection: $date, displayedComponents: .date)
        } footer: { if tx.externalID != nil { Text("Imported from your bank.") } }
        if tx.isIncome {
            Section {
                LabeledContent("Recorded as", value: tx.incomeKind == "gross" ? "Gross received by the business" : tx.incomeKind == "net" ? "Net transferred to personal" : "Income")
                if tx.incomeKind == "gross" { IncomeTypePicker(type: Binding(get: { IncomeTypes.type(of: category) }, set: { category = $0 })) }
                if let over = netOverAssigned {
                    Label("This month would have \(over.money) more assigned than Net to assign. Undo an assignment in Assign Net to match.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(Color.marginCoral)
                }
            } footer: { Text("To switch between Gross and Net, delete this entry and add it again.") }
        } else {
            Section("Ledger") {
                Picker("Account", selection: $scope) { Text("Personal").tag("personal"); Text("Business").tag("business") }.pickerStyle(.segmented)
                Picker("Category", selection: $category) { ForEach(categoryOptions, id: \.self) { Text($0).tag($0) } }.accessibilityIdentifier("category")
                SplitEditor(draft: $split, total: value, main: category, options: categoryOptions)
                if scope == "personal" { Toggle("This was necessary", isOn: $essential) }
                if scope == "business", !jobs.isEmpty {
                    Picker("For job", selection: $jobID) {
                        Text("Not tied to a job").tag(UUID?.none)
                        ForEach(jobs) { job in Text("\(job.title) · \(job.date.formatted(date: .abbreviated, time: .omitted))").tag(job.jobID) }
                    }
                }
            }
        }
    }.keepsSplitFieldInView().numberPadDone().navigationTitle("Edit entry").saveProblem($problem)
     .onAppear(perform: load)
     .onChange(of: Fields(tx)) { if loaded { takeNewer() } }     // its category may have a new name, which is the one to pick from now
     .onChange(of: scope) {
        guard loaded else { return }
        // The other ledger has its own categories, so the split starts over (and comes back if they switch back).
        split = !tx.isIncome && scope == tx.ledgerScope ? SplitDraft(parts: tx.splitParts) : SplitDraft()
        if scope == tx.ledgerScope { category = tx.category } else if !categoryOptions.contains(category) { category = categoryOptions.first ?? "" }
     }
     .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(!canSave) }
     } } }

    private func load() {
        guard !loaded else { return }
        let now = Fields(tx)
        title = now.title; amount = now.amount; isRefund = now.isRefund; date = now.date
        scope = now.scope; category = now.category; essential = now.essential; jobID = tx.jobID; loadedJobID = tx.jobID
        split = SplitDraft(parts: now.parts); shownSplit = split; shown = now
        loaded = true
    }
    /// Fields the person left alone take what the entry has now: another device, or a bank sync, may have changed it while this was open.
    private func takeNewer() {
        guard let shown, case let now = Fields(tx), now != shown else { return }
        if title == shown.title { title = now.title }
        if amount == shown.amount { amount = now.amount }
        if isRefund == shown.isRefund { isRefund = now.isRefund }
        if date == shown.date { date = now.date }
        if essential == shown.essential { essential = now.essential }
        // Where it's filed is one choice: the ledger, its category and the split.
        if scope == shown.scope, category == shown.category, split.isSame(as: shownSplit) { scope = now.scope; category = now.category; split = SplitDraft(parts: now.parts); shownSplit = split }
        self.shown = now
    }

    private func save() {
        // iCloud de-duplication can remove this copy while the sheet is open; writing to it then would crash.
        guard tx.modelContext != nil, !tx.isDeleted else { dismiss(); return }
        takeNewer()
        guard canSave, let value else { return }
        let originalTitle = tx.title, oldDate = tx.date
        tx.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if date != oldDate { tx.date = Calendar.books.entryDate(for: date) }
        if tx.isIncome {
            tx.amount = value
            if tx.incomeKind == "gross", category != tx.category { tx.category = category }
            // A job's tax set-aside keeps its amount (that money really moved; Undo on the job card changes it) and
            // follows the job to its corrected month.
            if tx.incomeKind == "gross", let id = tx.jobID?.uuidString, oldDate != date {
                for decision in allocations where decision.target == id && JobTaxSetAside.isDecision(decision) {
                    decision.monthStart = Calendar.books.startOfMonth(for: date); decision.monthKey = Calendar.books.monthKey(for: date)
                }
            }
        } else {
            let changedCategory = category != tx.category || scope != tx.ledgerScope
            tx.amount = isRefund ? -value : value
            tx.splitsJSON = split.stored(scope: scope, isRefund: isRefund)
            tx.ledgerScope = scope; tx.category = category; tx.isEssential = scope == "personal" ? essential : true
            if scope != "business" { tx.jobID = nil } else if jobID != loadedJobID { tx.jobID = jobID }
            // A corrected category is the one to use for this merchant next time — under the bank's original
            // description too, since that's what the next import will carry.
            if changedCategory, !split.isSplit {
                // One rule per distinct merchant key (the rules list doesn't see rows inserted during this save).
                var seen = Set<String>()
                for name in [tx.title, originalTitle, tx.externalName ?? ""] {
                    guard let key = MerchantRules.learnableKey(name), seen.insert(key).inserted else { continue }
                    MerchantRule.learn(title: name, scope: scope, category: category, rules: rules, in: context)
                }
            }
        }
        problem = BudgetEditor.saveProblem(context); if problem == nil { dismiss() }
    }
}

extension View {
    /// Says that a form couldn't be saved. It stays open with what was typed.
    func saveProblem(_ problem: Binding<String?>) -> some View {
        alert("That wasn’t saved", isPresented: Binding(get: { problem.wrappedValue != nil }, set: { if !$0 { problem.wrappedValue = nil } })) { Button("OK", role: .cancel) {} } message: { Text(problem.wrappedValue ?? "") }
    }
}

// MARK: - Tax set-aside from job payments

enum JobTaxSetAside {
    /// Jobs paid recently enough to still offer a set-aside.
    static let offerDays = 45

    /// The tax year a job's Gross belongs to: its own year (a job paid in early January counts toward the new year, even
    /// while last year's last installment is still due).
    static func year(of job: Transaction) -> Int { Calendar.books.component(.year, from: job.date) }

    /// The share of Gross to set aside for a tax year (0 when there's nothing to estimate yet).
    static func rate(transactions: [Transaction], trips: [MileageEntry], settings: FinanceSettings?, year: Int, now: Date = .now) -> Double {
        EstimatedTax.setAsideRate(entries: transactions.ledgerEntries, trips: trips, profile: settings?.taxProfile ?? TaxProfile(), year: year, now: now)
    }
    static func isDecision(_ allocation: NetAllocation) -> Bool { allocation.kind == AllocationKinds.grossTax || allocation.kind == AllocationKinds.grossTaxSkipped }
    /// Every decision recorded for a job (more than one only if two devices decided before syncing).
    static func decisions(for job: Transaction, allocations: [NetAllocation]) -> [NetAllocation] {
        guard let id = job.jobID?.uuidString else { return [] }
        return allocations.filter { $0.target == id && isDecision($0) }
    }
    /// The decision that counts: a set-aside beats a "not now".
    static func decision(for job: Transaction, allocations: [NetAllocation]) -> NetAllocation? {
        let all = decisions(for: job, allocations: allocations)
        return all.first { $0.kind == AllocationKinds.grossTax } ?? all.first
    }
    /// Recent Gross payments, since the feature started, with no decision yet; newest first.
    static func pending(transactions: [Transaction], allocations: [NetAllocation], since: Date?, now: Date = .now) -> [Transaction] {
        let cutoff = max(Calendar.books.date(byAdding: .day, value: -offerDays, to: now) ?? .distantPast, since.map { Calendar.books.startOfDay(for: $0) } ?? .distantPast)
        let decided = Set(allocations.filter(isDecision).map(\.target))
        return transactions.filter { $0.isIncome && $0.incomeKind == "gross" && $0.amount > 0 && $0.date >= cutoff && $0.date < Calendar.books.endOfDay(for: now) && $0.jobID.map { !decided.contains($0.uuidString) } == true }
            .sorted { $0.date > $1.date }
    }
    /// Records the decision. The set-aside belongs to the month the job paid, so it covers that month's tax line.
    @MainActor static func record(_ job: Transaction, amount: Double, in context: ModelContext) {
        guard let id = job.jobID?.uuidString else { return }
        context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: Calendar.books.startOfMonth(for: job.date), target: id,
                                     kind: amount > 0 ? AllocationKinds.grossTax : AllocationKinds.grossTaxSkipped, amount: max(0, amount)))
        try? context.save()
    }
}

/// Today: "Riverside family paid $9,000. Set aside $2,551 for taxes?"
struct TaxSetAsideCard: View {
    @Environment(\.modelContext) private var context
    @Query private var allocations: [NetAllocation]
    @Query private var settingsList: [FinanceSettings]
    @Query private var trips: [MileageTrip]
    @Query private var bookedJobs: [BookedJob]
    @State private var answeredAt = Date.distantPast
    let transactions: [Transaction]

    var body: some View {
        let settings = FinanceSettings.pick(settingsList), trips = trips.entries(bookings: bookedJobs)
        let pending = JobTaxSetAside.pending(transactions: transactions, allocations: allocations, since: settings?.taxSetAsideSince)
        // The newest job whose tax year has something to estimate (a year with no profit yet has a 0% rate); "more"
        // counts only the others that would show an offer too.
        var rates: [Int: Double] = [:]
        let offerable = pending.compactMap { job -> (job: Transaction, rate: Double)? in
            let year = JobTaxSetAside.year(of: job)
            let rate = rates[year] ?? JobTaxSetAside.rate(transactions: transactions, trips: trips, settings: settings, year: year)
            rates[year] = rate
            return rate > 0 ? (job, rate) : nil
        }
        if let offer = offerable.first { card(offer.job, rate: offer.rate, more: offerable.count - 1) }
    }

    @ViewBuilder private func card(_ job: Transaction, rate: Double, more: Int) -> some View {
        let amount = TaxSetAside.amount(gross: job.amount, rate: rate)
        VStack(alignment: .leading, spacing: 10) {
                Label("\(job.title) paid \(job.amount.money)", systemImage: "percent").font(.headline)
                Text("Set aside \(amount.money) (\(rate.formatted(.percent.precision(.fractionLength(0))))) for \(String(JobTaxSetAside.year(of: job))) taxes? Move it to your tax savings, and Stabilis counts it in your tax reserve.")
                    .font(.subheadline).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack { setAsideButtons(job, amount: amount) }
                    VStack(alignment: .leading) { setAsideButtons(job, amount: amount) }
                }
                if more > 0 { Text("\(more) more in Plan › Income").font(.caption).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading).marginCard()
    }

    @ViewBuilder private func setAsideButtons(_ job: Transaction, amount: Double) -> some View {
        Button("Set aside \(amount.money)") { answer(job, amount) }.buttonStyle(.borderedProminent).tint(.marginInk)
        Button("Not now") { answer(job, 0) }.buttonStyle(.bordered)
            .accessibilityLabel("Not now: don’t set aside tax for \(job.title)")
    }
    /// The next job takes this one's place at once: a second tap meant for this one isn't an answer about that one.
    private func answer(_ job: Transaction, _ amount: Double) {
        guard abs(answeredAt.timeIntervalSinceNow) > 0.7 else { return }
        answeredAt = .now; JobTaxSetAside.record(job, amount: amount, in: context)
    }
}

/// Plan › Income job card: the set-aside for this job, or an offer to make one.
struct JobTaxSetAsideRow: View {
    @Environment(\.modelContext) private var context
    let job: Transaction
    /// This job's decisions and its year's set-aside rate, computed once by the list rather than per row.
    let decisions: [NetAllocation]; let rate: Double

    var body: some View {
        let decision = decisions.first { $0.kind == AllocationKinds.grossTax } ?? decisions.first
        if let decision, decision.kind == AllocationKinds.grossTax {
            HStack {
                Label("\(decision.amount.money) set aside for taxes", systemImage: "checkmark.circle.fill").font(.caption.bold()).foregroundStyle(.green)
                Spacer()
                Button("Undo") { decisions.forEach(context.delete); try? context.save() }.font(.caption.bold()).tint(.marginCoral)
                    .accessibilityLabel("Undo the tax set-aside for \(job.title)")
            }
        } else if job.amount > 0, rate > 0 {
            let amount = TaxSetAside.amount(gross: job.amount, rate: rate)
            Button {
                decisions.forEach(context.delete)   // a "not now" is replaced by the set-aside
                JobTaxSetAside.record(job, amount: amount, in: context)
            } label: { Label("Set aside \(amount.money) for taxes", systemImage: "percent") }.font(.caption.bold()).tint(.marginInk)
        }
    }
}

// MARK: - Reminders

/// Schedules the reminders the person turned on as local notifications. Rebuilt from scratch each time (the app
/// calls this when it opens and closes), so they always reflect the latest numbers.
enum Reminders {
    static let prefix = "margin."

    @MainActor private static var last: Task<Void, Never>?
    /// One at a time: an earlier run that finishes later would remove what this one just added.
    @MainActor static func reschedule(context: ModelContext, now: Date = .now) async {
        let before = last, run = Task { await before?.value; await rebuild(context: context, now: now) }
        last = run; await run.value
    }
    @MainActor private static func rebuild(context: ModelContext, now: Date) async {
        let center = UNUserNotificationCenter.current()
        let ours = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
        // Asked for before anything is read: while waiting, a sync can delete a record that's been read already.
        let status = await center.notificationSettings().authorizationStatus
        let paused = ((try? context.fetch(FetchDescriptor<PauseItem>())) ?? []).filter { $0.status == PausePolicy.Status.waiting.rawValue }.map { (id: $0.id, title: $0.title, amount: $0.amount, addedAt: $0.addedAt) }
        guard let settings = FinanceSettings.pick((try? context.fetch(FetchDescriptor<FinanceSettings>())) ?? []),
              settings.remindBills || settings.remindNet || settings.remindTaxes || settings.remindWeekly || !paused.isEmpty else { center.removePendingNotificationRequests(withIdentifiers: ours); return }
        guard status == .authorized || status == .provisional else { center.removePendingNotificationRequests(withIdentifiers: ours); return }

        let transactions = (try? context.fetch(FetchDescriptor<Transaction>())) ?? []
        let categories = (try? context.fetch(FetchDescriptor<BudgetCategory>())) ?? []
        let allocations = (try? context.fetch(FetchDescriptor<NetAllocation>())) ?? []
        let payments = (try? context.fetch(FetchDescriptor<EstimatedTaxPayment>())) ?? []
        let trips = ((try? context.fetch(FetchDescriptor<MileageTrip>())) ?? []).entries(bookings: (try? context.fetch(FetchDescriptor<BookedJob>())) ?? [])
        let calendar = Calendar.books
        let entries = transactions.ledgerEntries
        let bills = categories.compactMap { c -> (name: String, dueDay: Int, amount: Double, paidThisMonth: Bool)? in
            guard let day = c.dueDay, !c.isFund, c.name.caseInsensitiveCompare(settings.taxLineName) != .orderedSame else { return nil }
            return (c.name, day, c.monthlyLimit, BillPayments.isPaid(BillPayments.paid(c.name, dueDay: day, planned: c.monthlyLimit, in: now, entries: entries, now: now), planned: c.monthlyLimit))
        }
        let year = EstimatedTax.plannerYear(now: now, entries: entries, paidYears: payments.map(\.taxYear))
        let yearPayments = EstimatedTaxPayment.posted(payments, through: now).filter { $0.taxYear == year }
        let plan = EstimatedTax.plan(report: ScheduleC.report(entries: transactions.ledgerEntries.posted(through: now), trips: trips.driven(through: now), year: year), profile: settings.taxProfile(for: year),
                                     paidFederal: yearPayments.filter { !$0.isState }.reduce(0) { $0 + $1.amount },
                                     paidState: yearPayments.filter(\.isState).reduce(0) { $0 + $1.amount }, reserve: 0, now: now)
        let taxDue = plan.next.map { (date: $0.dueDate, amount: plan.dueNextFederal + plan.dueNextState, quarter: $0.quarter) }
        let netArrived = transactions.filter { $0.isIncome && $0.incomeKind == "net" && $0.ledgerScope == "personal" && $0.date < calendar.endOfDay(for: now) }.map(\.date).max()
        let plans = ReminderSchedule.plan(bills: bills, paidEarly: BillPayments.paidEarly(bills, entries: entries, now: now),
                                          leftToAssign: NetAssignment.leftToAssign(entries: entries, categories: categories, allocations: allocations, taxPayments: payments, settings: settings, now: now), netArrived: netArrived,
                                          nextTaxDue: taxDue, includeBills: settings.remindBills, includeNet: settings.remindNet,
                                          includeTaxes: settings.remindTaxes, now: now)
        // Parked purchases and the weekly check-in first: they're few, and asked for one by one.
        var all = ReminderSchedule.pauses(paused, now: now) + (settings.remindWeekly ? [ReminderSchedule.weekly(now: now)].compactMap { $0 } : []) + plans
        if AppLock.isEnabled { all = all.map(\.withoutDetails) }
        // Add (same id replaces) before removing what's no longer planned, so being suspended partway through never
        // leaves the person with no reminders.
        let keep = Array(all.prefix(50))   // iOS keeps at most 64 pending per app
        for reminder in keep {
            let content = UNMutableNotificationContent(); content.title = reminder.title; content.body = reminder.body; content.sound = .default
            if let screen = reminder.screen { content.userInfo = [AppRouter.key: screen.rawValue] }
            try? await center.add(UNNotificationRequest(identifier: prefix + reminder.id, content: content, trigger: trigger(at: reminder.date)))
        }
        let planned = Set(keep.map { prefix + $0.id })
        center.removePendingNotificationRequests(withIdentifiers: ours.filter { !planned.contains($0) })
    }

    /// The parts say which calendar they're in. Without it iOS reads them in the phone's own, and a 2026 there may be long past.
    /// 9 AM stays 9 AM after a flight.
    static func trigger(at date: Date) -> UNCalendarNotificationTrigger {
        var parts = Calendar.books.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .autoupdatingCurrent
        parts.calendar = calendar
        return UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
    }

    /// Asks for permission the first time a reminder is turned on. False if the person declined (now or before).
    static func requestPermission() async -> Bool {
        let center = UNUserNotificationCenter.current()
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: return true
        case .denied: return false
        default: return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        }
    }
}

/// Settings › Reminders.
struct RemindersSection: View {
    @Environment(\.modelContext) private var context
    @Bindable var settings: FinanceSettings
    @State private var denied = false

    var body: some View {
        Section {
            Toggle("Bills coming due", isOn: binding(\.remindBills))
            Toggle("Net waiting to be assigned", isOn: binding(\.remindNet))
            Toggle("Quarterly tax deadlines", isOn: binding(\.remindTaxes))
            Toggle("Weekly check-in", isOn: binding(\.remindWeekly))
            if denied {
                Text("Notifications are off for Stabilis, so these reminders can’t arrive.").font(.caption).foregroundStyle(Color.marginCoral)
                Button("Turn on in Settings") { if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) } }
            }
        } header: { Text("Reminders") } footer: {
            Text("At 9 AM: two days before a bill is due, the morning after Net arrives if it’s still unassigned, a week before an estimated-tax payment, and on the first day of the week for a look back at the last one. Paused purchases remind you when their 24 hours are up.")
        }
        .task {
            // Reflect a change made in the Settings app since the last visit.
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            denied = status == .denied && (settings.remindBills || settings.remindNet || settings.remindTaxes || settings.remindWeekly)
        }
    }

    private func binding(_ key: ReferenceWritableKeyPath<FinanceSettings, Bool>) -> Binding<Bool> {
        Binding(get: { settings[keyPath: key] }, set: { on in
            settings[keyPath: key] = on; try? context.save()
            Task { @MainActor in
                if on, !(await Reminders.requestPermission()) { settings[keyPath: key] = false; try? context.save(); denied = true }
                await Reminders.reschedule(context: context)
            }
        })
    }
}
