import SwiftUI
import SwiftData
import Combine

/// Keeps the widget's numbers current. Its own view, so they're worked out when the money or the day changes and not each time
/// the app switches tabs.
private struct WidgetUpdater: View {
    let day: Date
    @Query private var transactions: [Transaction]
    @Query private var categories: [BudgetCategory]
    @Query private var settings: [FinanceSettings]
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var lineChanges: [LineChange]
    private struct Update: Equatable { let snapshot: WidgetSnapshot; let day: Date }
    var body: some View {
        let _ = lineChanges.count     // a deleted line's plan may arrive from iCloud after the deletion
        // The day is part of it, so coming back to the app always publishes, even the same numbers.
        let update = Update(snapshot: NetAssignment.widgetSnapshot(entries: transactions.ledgerEntries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: FinanceSettings.pick(settings), now: day), day: day)
        Color.clear.onChange(of: update, initial: true) { _, new in WidgetBridge.publish(new.snapshot) }
    }
}

struct RootView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \Transaction.date, order: .reverse) private var transactions: [Transaction]
    @Query private var categories: [BudgetCategory]
    @Query private var goals: [SavingsGoal]
    @Query private var bookedJobs: [BookedJob]
    @Query private var financeSettings: [FinanceSettings]
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var lineChanges: [LineChange]
    @Query private var openings: [OpeningBalance]
    @AppStorage("margin.seeded") private var seeded = false
    @AppStorage("margin.ledgerV2Migrated") private var ledgerV2Migrated = false
    @AppStorage("margin.bankSkippedTransactionIDs") private var skippedJSON = "[]"
    @ObservedObject private var bank = BankSyncViewModel.shared
    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var lock = AppLock.shared
    @State private var referenceDay = Date.now
    @State private var selectedTab = 0
    @State private var showAdd = false

    /// Synced bank transactions ready for a decision (Bank accounts lists them).
    private var toReview: Int {
        guard !bank.reviewTransactions.isEmpty else { return 0 }
        let start = TrackingStart.day(FinanceSettings.pick(financeSettings)?.trackingStart)
        return BankReview.awaiting(bank.reviewTransactions.filter { TrackingStart.includes($0.date, from: start) }.map { ($0.id, $0.pending) }, imported: Set(transactions.compactMap(\.externalID)),
                                   skipped: Set((try? JSONDecoder().decode([String].self, from: Data(skippedJSON.utf8))) ?? [])).ready
    }

    private var tabs: some View {
        TabView(selection: $selectedTab) {
            NavigationStack { TodayView(referenceDay: referenceDay, transactions: transactions, categories: categories, goals: goals, bookedJobs: bookedJobs, toReview: toReview) }
                .tabItem { Label("Today", systemImage: "sun.max.fill") }.badge(toReview).tag(0)
            NavigationStack { PlanView(day: referenceDay, transactions: transactions, categories: categories, bookedJobs: bookedJobs) }
                .tabItem { Label("Plan", systemImage: "chart.pie.fill") }.tag(1)
            Color.clear.tabItem { Label("Add", systemImage: "plus.circle.fill") }.tag(2)
            NavigationStack { ActivityView(day: referenceDay, transactions: transactions) }
                .tabItem { Label("Activity", systemImage: "list.bullet.rectangle") }.tag(3)
            NavigationStack { ReportsView(day: referenceDay, transactions: transactions, categories: categories) }
                .tabItem { Label("Reports", systemImage: "chart.bar.doc.horizontal.fill") }.tag(4)
        }
    }

    /// What counts toward the first month: the other device's choices arrive a few at a time.
    private var countedOpenings: Int { openings.filter(\.isCounted).map { "\($0.accountID) \($0.balance)" }.sorted().hashValue }
    /// Changes when something that `removeSyncDuplicates` looks at arrives from iCloud.
    private var synced: [Int] {
        let plan = Set(categories.map { "\($0.name) \($0.kind) \($0.monthlyLimit)" })
        return [categories.count, goals.count, financeSettings.count, allocations.count, transactions.count, lineChanges.count, openings.count, plan.hashValue, allocations.map(\.amount).hashValue]
    }
    private var ledgerTabs: some View {
        tabs.tint(.marginInk)
            .onChange(of: selectedTab) { previous, value in
                if value == 2 { showAdd = true; selectedTab = previous }
            }
            .sheet(isPresented: $showAdd) { AddEntryView(transactions: transactions) }
            .task { seedAndMigrateIfNeeded(); await bank.autoSync() }
            .onChange(of: synced) {
                removeSyncDuplicates()
            }
            .onChange(of: countedOpenings) { OpeningBalances.updateEntry(in: context, mayRemove: false); try? context.save() }
            .onChange(of: FinanceSettings.pick(financeSettings)?.bankScopes, initial: true) { BankScopes.share(in: context) }
            .onChange(of: bank.syncStamp, initial: true) { OpeningBalances.record(bank.connections, transactions: bank.reviewTransactions, synced: bank.takeSynced(), in: context) }
    }

    var body: some View {
        ledgerTabs
            .background { LockWindow() }
            .background { WidgetUpdater(day: referenceDay) }
            // The lock has its own window; this only covers the moment before that window exists.
            .overlay { if lock.isLocked { Color.marginCream.ignoresSafeArea() } }
            // From a tapped reminder. Shown underneath the lock if there is one.
            .sheet(item: $router.screen) { screen in
                NavigationStack {
                    Group { switch screen { case .pauses: PauseListView(); case .checkIn: CheckInView(lastWeek: true) } }
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { router.screen = nil } } }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                referenceDay = Date.now
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    referenceDay = Date.now
                }
                if phase == .active { Task { await bank.autoSync() } }
                if phase == .background { BankRefresh.schedule() }
                if phase == .active || phase == .background { Task { await Reminders.reschedule(context: context) } }
            }
    }

    private func seedAndMigrateIfNeeded() {
        let finance = FinanceSettings.current(in: context)   // the money tools' settings (the rollover card needs them from day one)
        if finance.taxSetAsideSince == nil { finance.taxSetAsideSince = .now; try? context.save() }
        if !ledgerV2Migrated {
            // Existing income is preserved as money received by the business. We do not
            // invent a personal transfer; the user records Net only when it really moves.
            transactions.filter { $0.isIncome && $0.incomeKind == nil }.forEach {
                $0.ledgerScope = "business"; $0.incomeKind = "gross"
                if $0.jobID == nil { $0.jobID = UUID() }
            }
            transactions.filter { !$0.isIncome && $0.ledgerScope.isEmpty }.forEach { $0.ledgerScope = "personal" }
            if let legacy = try? context.fetch(FetchDescriptor<Paycheck>()) { legacy.forEach { context.delete($0) } }
            ledgerV2Migrated = true
        }
        // Only a starter budget is seeded, never sample transactions: with iCloud sync, fake entries
        // from a new device would land in the real ledger on every other device.
        guard !seeded, categories.isEmpty else { seeded = true; try? context.save(); removeSyncDuplicates(); return }
        // With iCloud on, a fresh install waits for the person's existing budget to sync down instead of
        // seeding a second copy (which de-duplication would later have to discard). Plan offers the
        // starter budget for someone who really is starting fresh.
        // (iCloud Drive can be off while CloudKit still syncs, so don't rely on the iCloud Drive token.)
        if MarginStore.isUsingCloudKit { try? context.save(); return }
        StarterBudget.insert(into: context)
    }

    /// Keeps one record per name, choosing the oldest (ties broken by id) so every device keeps the same one.
    private func removeSyncDuplicates() {
        // Lines and goals, and entries still under a name that has since changed.
        var changed = BudgetEditor.tidy(lines: categories, goals: goals, transactions: transactions, changes: lineChanges, in: context)
        // Two devices can import the same bank transaction before iCloud syncs: keep one per bank id.
        let duplicateGroups = Dictionary(grouping: transactions.filter { $0.externalID != nil }, by: { $0.externalID ?? "" }).values.filter { $0.count > 1 }
        if !duplicateGroups.isEmpty {
            func isGross(_ tx: Transaction) -> Bool { tx.isIncome && tx.incomeKind == "gross" && tx.jobID != nil }
            func repointBookings(from lost: UUID, to kept: UUID) {
                for booking in bookedJobs {
                    if booking.paidJobID == lost { booking.paidJobID = kept }
                    if booking.ignoredPaymentIDs.contains(lost) { booking.ignoredPaymentIDs = booking.ignoredPaymentIDs.map { $0 == lost ? kept : $0 } }
                }
            }
            let grossJobs = Set(transactions.filter(isGross).compactMap(\.jobID))
            for group in duplicateGroups {
                // The survivor depends only on the copies themselves, never on what else has synced yet, so every
                // device keeps the same copy even mid-sync: a Gross over any other kind (one device may have filed the
                // deposit as personal), then the lowest id. Links on the removed copy are moved onto it below.
                let sorted = group.sorted { (isGross($0) ? 0 : 1, $0.id.uuidString) < (isGross($1) ? 0 : 1, $1.id.uuidString) }
                let survivor = sorted[0]
                for loser in sorted.dropFirst() {
                    // A standalone Net's own id is referenced only by bookings; a job id has other entries pointing at it.
                    func isStandaloneID(_ id: UUID) -> Bool { !grossJobs.contains(id) && !transactions.contains { $0.jobID == id && $0.id != loser.id && $0.id != survivor.id } }
                    if isGross(loser), isGross(survivor), let lost = loser.jobID, let kept = survivor.jobID, lost != kept {
                        // A Gross's jobID is the job itself, so two copies of one Gross are one job: whatever points
                        // at the removed copy's job moves to the survivor's.
                        for tx in transactions where tx.jobID == lost && tx.id != loser.id { tx.jobID = kept }
                        for allocation in allocations where allocation.target == lost.uuidString { allocation.target = kept.uuidString }
                        repointBookings(from: lost, to: kept)
                    } else if isGross(survivor), let lost = loser.jobID, let kept = survivor.jobID, lost != kept, isStandaloneID(lost) {
                        // The other device filed the deposit as a Net: its "paid by this" / "not this one" marks move to the job.
                        repointBookings(from: lost, to: kept)
                    } else if !isGross(loser), !isGross(survivor), loser.isIncome == survivor.isIncome, loser.incomeKind == survivor.incomeKind {
                        // A Net's or expense's jobID points at a Gross's job (never merged: that would fuse two jobs),
                        // or, for a Net with no Gross, is its own id that bookings may reference.
                        let loserLinked = loser.jobID.map(grossJobs.contains) ?? false
                        let survivorLinked = survivor.jobID.map(grossJobs.contains) ?? false
                        // Only a Net's own id can be a standalone payment that bookings reference; an expense's job id
                        // is always some job's, so bookings are never moved for expenses (that would swap jobs).
                        let isNet = survivor.isIncome && survivor.incomeKind == "net"
                        if loserLinked, !survivorLinked, let job = loser.jobID {
                            // Keep the link the person made on the other device; bookings that pointed at this Net now
                            // point at the job it belongs to.
                            if isNet, let old = survivor.jobID, isStandaloneID(old) { repointBookings(from: old, to: job) }
                            survivor.jobID = job
                        } else if isNet, !loserLinked, survivorLinked, let lost = loser.jobID, let job = survivor.jobID, lost != job, isStandaloneID(lost) {
                            repointBookings(from: lost, to: job)  // the other device's copy was a standalone Net a booking claimed
                        } else if isNet, !loserLinked, !survivorLinked, let lost = loser.jobID, let kept = survivor.jobID, lost != kept, isStandaloneID(lost) {
                            repointBookings(from: lost, to: kept)
                        }
                    }
                    context.delete(loser); changed = true
                }
            }
        }
        // A booking mark made on a standalone bank transfer can reach this device after the transfer was merged into
        // its job here. Bank-imported transfers' original ids are derivable, so point such marks at the live entry.
        let liveJobs = Set(transactions.filter { !$0.isDeleted }.compactMap(\.jobID))
        let byBankJob = Dictionary(transactions.filter { !$0.isDeleted && $0.isIncome && $0.incomeKind == "net" }.compactMap { tx in
            tx.externalID.flatMap { ext in tx.jobID.map { (BankAccountsView.bankJobID(ext), $0) } } }, uniquingKeysWith: { a, _ in a })
        for booking in bookedJobs {
            if let paid = booking.paidJobID, !liveJobs.contains(paid), let live = byBankJob[paid], live != paid { booking.paidJobID = live; changed = true }
            if booking.ignoredPaymentIDs.contains(where: { !liveJobs.contains($0) && byBankJob[$0] != nil }) {
                booking.ignoredPaymentIDs = booking.ignoredPaymentIDs.map { liveJobs.contains($0) ? $0 : (byBankJob[$0] ?? $0) }; changed = true
            }
        }
        // Each device may create money-tool settings before iCloud delivers the other's: fold them into the oldest.
        // Two devices can each decide a job's tax set-aside before syncing: keep one decision per job, a set-aside
        // over a "not now", the earliest of equals.
        for group in Dictionary(grouping: allocations.filter(JobTaxSetAside.isDecision), by: \.target).values where group.count > 1 {
            let keep = group.sorted { ($0.kind == AllocationKinds.grossTax ? 0 : 1, $0.date, $0.id.uuidString) < ($1.kind == AllocationKinds.grossTax ? 0 : 1, $1.date, $1.id.uuidString) }[0]
            group.filter { $0.id != keep.id }.forEach { context.delete($0); changed = true }
        }
        if financeSettings.count > 1, let keep = FinanceSettings.pick(financeSettings) {
            for other in financeSettings where other.id != keep.id { keep.absorb(other); context.delete(other); changed = true }
        }
        if changed { try? context.save() }
        OpeningBalances.removeDuplicates(in: context)
    }
}

struct TodayView: View {
    let referenceDay: Date
    @Environment(\.modelContext) private var context
    let transactions: [Transaction]; let categories: [BudgetCategory]; let goals: [SavingsGoal]; let bookedJobs: [BookedJob]; let toReview: Int
    @State private var showAfford = false
    @State private var editingTx: Transaction?
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var settingsList: [FinanceSettings]
    @Query private var lineChanges: [LineChange]
    @Query private var trips: [MileageTrip]
    private var facts: MoneyFacts {
        MoneyFacts(transactions: transactions, categories: categories, bookedJobs: bookedJobs, allocations: allocations, taxPayments: taxPayments, trips: trips, settings: FinanceSettings.pick(settingsList))
    }
    private var greeting: String {
        switch Calendar.books.component(.hour, from: .now) { case 5..<12: "Good morning"; case 12..<17: "Good afternoon"; default: "Good evening" }
    }

    var body: some View {
        // Computed once: MoneyFacts walks every transaction.
        let facts = facts, safe = SafeToSpend.compute(entries: facts.entries, lines: facts.lines, funding: facts.funding, now: referenceDay)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) { Text("STABILIS").font(.caption.bold()).tracking(2); Text(greeting).font(.title2.bold()) }
                    Spacer()
                    NavigationLink { AccountView() } label: { Image(systemName: "gearshape").font(.title3).padding(10) }.tint(.marginInk).accessibilityLabel("Settings")
                    Image("MarginLogo")
                        .resizable().scaledToFill()
                        .frame(width: 46, height: 46)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(.white.opacity(0.8), lineWidth: 1))
                        .shadow(color: Color.marginInk.opacity(0.14), radius: 8, y: 4)
                }
                NavigationLink { SpendingExplanationView(transactions: transactions, categories: categories, funding: facts.funding, fundingThen: { day in
                    NetAssignment.funding(entries: facts.entries, categories: categories, allocations: allocations, taxPayments: taxPayments, settings: FinanceSettings.pick(settingsList), now: day)
                }) } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack { Text("SAFE TO SPEND TODAY").font(.caption.bold()).foregroundStyle(.white.opacity(0.65)); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.white) }
                    Text(safe.safeToday.money).font(.system(size: 52, weight: .bold, design: .rounded)).foregroundStyle(.white)
                    Text(safe.isHeldBack ? (safe.awaitingPay > 0.005 ? "what your pay covers so far" : "what’s here after the rest of your plan") : safe.spentToday > 0 ? "\(safe.spentToday.money) of today’s \(safe.dailyAllowance.money) already spent" : "from your personal plan — not business revenue").foregroundStyle(.white.opacity(0.75))
                    Divider().overlay(.white.opacity(0.2))
                    HStack { Label("\(safe.daysLeft) days left", systemImage: "calendar"); Spacer(); Text("\(safe.flexibleHere.money) flexible") }.font(.subheadline).foregroundStyle(.white.opacity(0.85))
                    if safe.isHeldBack { Text("Your plan has \(safe.flexibleLeft.money) flexible, but \(safe.reason("this month’s plan")). Bills come first.").font(.caption).foregroundStyle(.white.opacity(0.75)).accessibilityIdentifier("awaitingPay") }
                }.padding(22).background(Color.marginInk, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                }.buttonStyle(.plain).accessibilityIdentifier("safeToSpendDetails").accessibilityHint("Shows changes since yesterday")
                Button { showAfford = true } label: {
                    HStack(spacing: 13) {
                        Image(systemName: "questionmark.bubble.fill").frame(width: 42, height: 42).background(Color.marginLime.opacity(0.5), in: RoundedRectangle(cornerRadius: 13))
                        VStack(alignment: .leading, spacing: 3) { Text("Can I afford it?").font(.headline); Text("Check a purchase against your plan and the money you’ve received").font(.caption).foregroundStyle(.secondary) }
                        Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.marginCard()
                }.buttonStyle(.plain)
                PauseCard()
                LeftToAssignCard(left: facts.leftToAssign)
                TaxSetAsideCard(transactions: transactions)
                RolloverCard(transactions: transactions, categories: categories)
                LeanRestoreCard(categories: categories)
                if facts.tracksPay, facts.planned > 0 { NavigationLink { LeanPlanView() } label: { CoverageCard(facts: facts) }.buttonStyle(.plain).accessibilityHint("Shows what could wait") }
                // By the budget's rule: a refund of an earlier month's purchase doesn't lower what this month spent.
                let monthExpenses = facts.entries.personalSpendingThisMonth(through: referenceDay).values.reduce(0, +)
                VStack(alignment: .leading, spacing: 12) {
                    HStack { Text("Personal spending this month").font(.headline); Spacer(); Text(monthExpenses.money).bold() }
                    ProgressView(value: min(max(monthExpenses, 0) / max(1, categories.reduce(0) { $0 + $1.monthlyLimit }), 1)).tint(.marginLime).scaleEffect(y: 2)
                    Text("Business money stays separate until you record an actual Net transfer.").font(.subheadline).foregroundStyle(.secondary)
                }.marginCard()
                BankCard(ready: toReview)
                MoneyToolsCard()
                HStack { Text("Recent activity").font(.title3.bold()); Spacer(); NavigationLink("See all") { ActivityView(day: referenceDay, transactions: transactions) }.font(.subheadline.bold()) }
                if categories.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Your budget isn’t set up yet. If you use Stabilis on another device, it arrives once iCloud syncs.").font(.subheadline).foregroundStyle(.secondary)
                        Button("Start with the starter budget") { StarterBudget.insert(into: context) }.buttonStyle(.borderedProminent).tint(.marginInk)
                    }.marginCard()
                }
                else if transactions.isEmpty { Text("Nothing recorded yet. Tap Add when you spend or when a job pays.").font(.subheadline).foregroundStyle(.secondary) }
                ForEach(transactions.lazy.filter { $0.incomeKind != OpeningMoney.kind }.prefix(4)) { tx in Button { editingTx = tx } label: { TransactionRow(tx: tx).contentShape(Rectangle()) }.buttonStyle(.plain) }
                if let goal = goals.main(lineChanges.history(.goal)) {
                    NavigationLink { GoalsView() } label: {
                        VStack(alignment: .leading, spacing: 12) {
                            Label(goal.name, systemImage: goal.icon).font(.headline)
                            HStack(alignment: .firstTextBaseline) { Text(goal.saved.money).font(.title.bold()); Text("of \(goal.target.money)").foregroundStyle(.secondary) }
                            ProgressView(value: goal.target > 0 ? min(max(0, goal.saved / goal.target), 1) : 1).tint(.marginMint)
                            Text(goal.saved >= goal.target ? "You’ve reached your \(goal.name)." : "You’re \((goal.target-goal.saved).money) away from your \(goal.name).").font(.subheadline).foregroundStyle(.secondary)
                            if goals.count > 1 { Text("\(goals.count - 1) more goal\(goals.count == 2 ? "" : "s")").font(.caption.bold()).foregroundStyle(.secondary) }
                        }.marginCard()
                    }.buttonStyle(.plain).accessibilityIdentifier("goals")
                } else if !categories.isEmpty {
                    NavigationLink { GoalsView() } label: { Label("Add a savings goal", systemImage: "star.fill").font(.headline).frame(maxWidth: .infinity, alignment: .leading).marginCard() }.buttonStyle(.plain).accessibilityIdentifier("goals")
                }
            }.padding()
        }.background(Color.marginCream.ignoresSafeArea()).navigationBarHidden(true)
        .sheet(isPresented: $showAfford) { AffordView(transactions: transactions, categories: categories, bookedJobs: bookedJobs, goals: goals) }
        .sheet(item: $editingTx) { TransactionEditView(tx: $0) }
    }
}

struct PlanView: View {
    @Environment(\.modelContext) private var context
    /// Not read: a new day has to be a change, or an app left open overnight goes on showing the old one. (Also in the screens below.)
    let day: Date
    let transactions: [Transaction]
    let categories: [BudgetCategory]
    let bookedJobs: [BookedJob]
    @Query private var financeSettings: [FinanceSettings]
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var lineChanges: [LineChange]
    @Query private var trips: [MileageTrip]
    @State private var section = 0
    private var planned: Double { categories.reduce(0) { $0 + $1.monthlyLimit } }
    /// NET INCOME includes Net from earlier months that's still here (it funds this month); PLANNED is what the plan needs
    /// from Net, since tax already set aside from Gross funds that much of the tax line.
    private var facts: MoneyFacts {
        MoneyFacts(transactions: transactions, categories: categories, bookedJobs: bookedJobs, allocations: allocations, taxPayments: taxPayments, trips: trips,
                   settings: FinanceSettings.pick(financeSettings), months: 1)
    }

    var body: some View {
        let _ = lineChanges.count     // a deleted line's plan may arrive from iCloud after the deletion
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Monthly plan").font(.largeTitle.bold())
                Picker("Plan section", selection: $section) { Text("Budget").tag(0); Text("Income").tag(1); Text("Bills").tag(2); Text("Forecast").tag(3) }.pickerStyle(.segmented)
                if section == 0 { budgetSection }
                if section == 1 { InterventionIncomeView(day: day, transactions: transactions) }
                if section == 2 { billsSection }
                if section == 3 { ForecastView(day: day, transactions: transactions, categories: categories, bookedJobs: bookedJobs) }
            }.padding()
        }.background(Color.marginCream.ignoresSafeArea()).navigationBarHidden(true)
    }

    private var budgetSection: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Only Net actually transferred into your personal account funds this plan.").font(.subheadline).foregroundStyle(.secondary)
            if categories.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Label("No budget yet", systemImage: "icloud.and.arrow.down").font(.headline)
                    Text("If you use Stabilis on another device, your budget appears here once iCloud finishes syncing. Starting fresh? Begin with the starter budget and adjust any line.").font(.subheadline).foregroundStyle(.secondary)
                    Button("Use the starter budget") { StarterBudget.insert(into: context) }.buttonStyle(.borderedProminent).tint(.marginInk)
                }.marginCard()
            }
            // Computed once: MoneyFacts walks every transaction.
            let facts = facts, carriedIn = facts.carry.money, netIn = facts.forecast.first?.inHand ?? 0, saved = facts.forecast.first?.saved ?? 0, past = facts.forecast.first?.overspent ?? 0, plannedFromNet = facts.plannedFromNetThisMonth
            HStack(spacing: 10) {
                PlanSummary(label: "NET INCOME", value: netIn, dark: true)
                PlanSummary(label: "PLANNED", value: plannedFromNet, dark: false)
                PlanSummary(label: "LEFT", value: netIn - saved - past - plannedFromNet, dark: false)
            }
            let notes = [saved > 0.005 ? "Left is after \(saved.money) you saved beyond the plan." : nil, past > 0.005 ? "Left is after \(past.money) that went past the plan: spending over a line, or next month’s bills." : nil, netIn > NetAssignment.monthNet(facts.entries) + carriedIn + 0.005 ? "Net is this month’s paycheck from your income buffer." : carriedIn > 0.005 ? "Net includes \(carriedIn.money) still here from earlier months." : nil,
                         facts.taxFromGrossThisMonth > 0.005 ? "Planned is after \(facts.taxFromGrossThisMonth.money) of tax set aside from job payments." : nil,
                         facts.carry.paidAheadTotal > 0.005 ? "Planned leaves out \(facts.carry.paidAheadTotal.money) of this month’s bills you paid last month." : nil].compactMap { $0 }
            if !notes.isEmpty { Text(notes.joined(separator: " ")).font(.caption).foregroundStyle(.secondary) }
            if !categories.isEmpty {
                NavigationLink { BudgetEditorView() } label: { Label("Edit budget", systemImage: "slider.horizontal.3").frame(maxWidth: .infinity) }.buttonStyle(.bordered).tint(.marginInk).accessibilityIdentifier("editBudget")
            }
            let spent = facts.entries.personalSpendingThisMonth(through: .now)
            ForEach(Dictionary(grouping: categories.inPlanOrder.enumerated(), by: \.element.groupName).sorted { $0.value[0].offset < $1.value[0].offset }, id: \.key) { group in
                VStack(alignment: .leading, spacing: 9) {
                    Text(group.key.uppercased()).font(.caption.bold()).tracking(1).accessibilityAddTraits(.isHeader)
                    ForEach(group.value.map(\.element)) { BudgetLineRow(category: $0, spent: spent[$0.name] ?? 0) }
                }
            }
        }
    }

    private var billsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Upcoming personal bills").font(.title2.bold())
            Text("Due dates stay separate from everyday spending so nothing sneaks up on you.").foregroundStyle(.secondary)
            // The tax line and sinking funds have due days for planning, but they're set-asides, not bills.
            let taxLine = FinanceSettings.pick(financeSettings)?.taxLineName ?? "Tax reserve"
            let entries = transactions.ledgerEntries
            ForEach(categories.filter { $0.dueDay != nil && !$0.isFund && $0.name.caseInsensitiveCompare(taxLine) != .orderedSame }.sorted { ($0.dueDay ?? 0) < ($1.dueDay ?? 0) }) { bill in
                // Net of refunds: a credit alone (or a charge fully refunded) doesn't mean the bill was paid.
                let paidAmount = BillPayments.paid(bill.name, dueDay: bill.dueDay ?? 1, planned: bill.monthlyLimit, in: .now, entries: entries, now: .now)
                let paid = BillPayments.isPaid(paidAmount, planned: bill.monthlyLimit)
                HStack(spacing: 12) {
                    VStack { Text("DUE").font(.caption2.bold()); Text("\(bill.dueDay ?? 0)").font(.title3.bold()) }
                        .frame(width: 48, height: 48).background(paid ? Color.marginMint.opacity(0.35) : Color.marginInk, in: RoundedRectangle(cornerRadius: 13)).foregroundStyle(paid ? Color.marginInk : Color.white)
                    VStack(alignment: .leading) { Text(bill.name).bold(); Text(paid ? "Paid \(paidAmount.money)" : paidAmount > 0.005 ? "Paid \(paidAmount.money) so far" : "Upcoming").font(.caption).foregroundStyle(.secondary) }
                    Spacer(); Text(bill.monthlyLimit.money).bold()
                }.accessibilityElement(children: .combine).marginCard()
            }
            RecurringChargesSection(transactions: transactions, categories: categories, bookedJobs: bookedJobs).padding(.top, 8)
        }
    }
}

struct InterventionIncomeView: View {
    @Environment(\.modelContext) private var context
    @Query private var allocations: [NetAllocation]
    @Query private var settingsList: [FinanceSettings]
    @Query private var allTrips: [MileageTrip]
    @Query private var bookedJobs: [BookedJob]
    let day: Date
    let transactions: [Transaction]
    @State private var selectedGross: Transaction?
    private var month: [Transaction] { transactions.posted(inMonthThrough: .now) }
    private func isThisMonth(_ date: Date) -> Bool { Calendar.books.isDate(date, equalTo: .now, toGranularity: .month) }
    /// This month's jobs, plus recent jobs still waiting on a personal transfer — otherwise a job paid
    /// late in a month vanishes on the 1st and its Net can never be recorded.
    private var recentGross: [Transaction] {
        let cutoff = Calendar.books.date(byAdding: .day, value: -90, to: .now) ?? .distantPast
        let end = Calendar.books.endOfDay(for: .now)
        return transactions.filter { $0.isIncome && $0.incomeKind == "gross" && $0.date >= cutoff && $0.date < end }.sorted { $0.date > $1.date }
    }
    private var gross: Double { month.filter { $0.isIncome && $0.incomeKind == "gross" }.reduce(0) { $0 + $1.amount } }
    private var net: Double { month.filter { $0.isIncome && $0.incomeKind == "net" }.reduce(0) { $0 + $1.amount } }

    var body: some View {
        // Set-aside rates per tax year and decisions per job, worked out once for every card.
        let shown = recentGross, jobs = Set(shown.compactMap(\.jobID)), linked = transactions.filter { $0.jobID.map(jobs.contains) ?? false }
        let transfers = Dictionary(grouping: linked.filter { $0.isIncome && $0.incomeKind == "net" }, by: \.jobID).mapValues { $0.sorted { $0.date < $1.date } }
        let costs = Dictionary(grouping: linked.filter { !$0.isIncome && $0.ledgerScope == "business" }, by: \.jobID)
        let isCurrent: (Transaction) -> Bool = { job in isThisMonth(job.date) || job.jobID.flatMap { transfers[$0] } == nil }
        // Older jobs that already have a transfer stay reachable so a later installment can be recorded.
        let grossEntries = shown.filter(isCurrent), earlierEntries = shown.filter { !isCurrent($0) }
        let settings = FinanceSettings.pick(settingsList), trips = allTrips.entries(bookings: bookedJobs)
        let rates = Dictionary(uniqueKeysWithValues: Set(shown.map(JobTaxSetAside.year(of:))).map { ($0, JobTaxSetAside.rate(transactions: transactions, trips: trips, settings: settings, year: $0)) })
        let decisions = Dictionary(grouping: allocations.filter(JobTaxSetAside.isDecision), by: \.target)
        let card = { (job: Transaction) in jobCard(job, recorded: job.jobID.flatMap { transfers[$0] } ?? [], costs: job.jobID.flatMap { costs[$0] } ?? [], rates: rates, decisions: decisions, trips: trips) }
        VStack(alignment: .leading, spacing: 14) {
            Text("Income is recorded when a job pays—not on a payroll schedule.").font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                IncomeTotalCard(title: "GROSS", amount: gross, note: "Received by business", dark: true)
                IncomeTotalCard(title: "NET", amount: net, note: "Transferred personal", dark: false)
            }
            ForEach(grossEntries) { card($0) }
            if grossEntries.isEmpty { ContentUnavailableView("No job income", systemImage: "briefcase", description: Text("Use Add to record money when a job pays.")) }
            if !earlierEntries.isEmpty {
                DisclosureGroup("Earlier jobs (\(earlierEntries.count))") { VStack(spacing: 12) { ForEach(earlierEntries) { card($0) } }.padding(.top, 8) }.tint(.marginInk)
            }
        }.sheet(item: $selectedGross) { RecordNetTransferView(grossEntry: $0, transactions: transactions) }
    }

    private func jobCard(_ job: Transaction, recorded: [Transaction], costs: [Transaction], rates: [Int: Double], decisions: [String: [NetAllocation]], trips: [MileageEntry]) -> some View {
        let end = Calendar.books.endOfDay(for: .now)
        let transfers = recorded.filter { $0.date < end }
        let scheduled = recorded.filter { $0.date >= end }
        return VStack(alignment: .leading, spacing: 10) {
            HStack { VStack(alignment: .leading) { Text(job.title).font(.headline); Text(job.date.formatted(date: .abbreviated, time: .omitted) + (IncomeTypes.all.contains(job.category) ? " · \(job.category)" : "")).font(.caption).foregroundStyle(.secondary) }; Spacer(); Text(job.amount.money).bold() }
            let spentOnJob = costs.filter { $0.date < end }.reduce(0) { $0 + $1.amount }
            let driven = MileageLog.summary(trips.filter { $0.jobID != nil && $0.jobID == job.jobID && $0.date < end })
            if spentOnJob != 0 || driven.miles > 0 {
                let profit = job.amount - spentOnJob - driven.deduction
                HStack { Text("Job expenses \(spentOnJob.money)"); Spacer(); Text("Profit \(profit.money)\(job.amount > 0 ? " · \((profit / job.amount).wholePercent)" : "")").bold() }
                    .font(.caption).foregroundStyle(.secondary)
                if driven.miles > 0 { Text("Profit is after \(driven.deduction.money) for \(driven.miles.formatted(.number.precision(.fractionLength(0...1)))) miles, a deduction rather than cash spent.").font(.caption).foregroundStyle(.secondary) }
            }
            JobTaxSetAsideRow(job: job, decisions: job.jobID.flatMap { decisions[$0.uuidString] } ?? [], rate: rates[JobTaxSetAside.year(of: job)] ?? 0)
            Divider()
            if !transfers.isEmpty {
                HStack { Label(transfers.count == 1 ? "Net transferred" : "Net transferred (\(transfers.count))", systemImage: "arrow.right.circle.fill"); Spacer(); Text(transfers.reduce(0) { $0 + $1.amount }.money).bold() }.foregroundStyle(.green)
            }
            ForEach(scheduled) { transfer in
                LabeledContent("Scheduled Net · \(transfer.date.formatted(date: .abbreviated, time: .omitted))", value: transfer.amount.moneyExact)
            }
            if !recorded.isEmpty {
                Button("Record another transfer") { selectedGross = job }.font(.caption.bold()).tint(.marginInk)
            } else {
                HStack { Text("No personal transfer recorded").font(.subheadline).foregroundStyle(.secondary); Spacer(); Button("Record Net") { selectedGross = job }.buttonStyle(.borderedProminent).tint(.marginInk) }
            }
        }.marginCard()
    }
}

struct IncomeTotalCard: View {
    let title: String; let amount: Double; let note: String; let dark: Bool
    var body: some View { VStack(alignment: .leading, spacing: 5) { Text(title).font(.caption.bold()).tracking(1); Text(amount.money).font(.title2.bold()); Text(note).font(.caption).opacity(0.75) }.frame(maxWidth: .infinity, alignment: .leading).padding(15).background(dark ? Color.marginInk : Color.marginMint, in: RoundedRectangle(cornerRadius: 18)).foregroundStyle(dark ? Color.white : Color.marginInk) }
}

struct RecordNetTransferView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    @Query private var bookedJobs: [BookedJob]
    let grossEntry: Transaction
    let transactions: [Transaction]
    @State private var amount = ""; @State private var date = Date()
    @State private var existingID: UUID?; @State private var recorded = false
    private var existing: Transaction? { existingID.flatMap { id in unlinkedTransfers.first { $0.id == id } } }

    @State private var problem: String?
    /// Transfers already recorded (e.g. a bank import left "Not linked") that aren't tied to any job's Gross.
    private var unlinkedTransfers: [Transaction] {
        let grossJobIDs = Set(transactions.filter { $0.isIncome && $0.incomeKind == "gross" }.compactMap(\.jobID))
        let from = Calendar.books.date(byAdding: .day, value: -3, to: grossEntry.date) ?? grossEntry.date
        return transactions.filter { $0.isIncome && $0.incomeKind == "net" && $0.date >= from && !($0.jobID.map(grossJobIDs.contains) ?? false) }
    }

    /// iCloud can take this record away while the sheet is open; reading it then could crash.
    var body: some View {
        if grossEntry.modelContext == nil || grossEntry.isDeleted { Color.clear.onAppear { dismiss() } } else { form }
    }
    private var form: some View { NavigationStack { Form {
        Section("Job") { LabeledContent("Name", value: grossEntry.title); LabeledContent("Gross received", value: grossEntry.amount.money) }
        if !unlinkedTransfers.isEmpty {
            Section {
                Picker("Transfer", selection: $existingID) {
                    Text("Record a new transfer").tag(UUID?.none)
                    ForEach(unlinkedTransfers) { tx in Text("\(tx.title) · \(tx.amount.moneyExact) · \(tx.date.formatted(date: .abbreviated, time: .omitted))").tag(Optional(tx.id)) }
                }
            } header: { Text("Already recorded?") } footer: { Text("Link a transfer you already imported so it isn’t counted twice.") }
        }
        if existing == nil {
            Section("Actual personal transfer") { TextField("Net amount", text: $amount).keyboardType(.decimalPad); DatePicker("Transfer date", selection: $date, displayedComponents: .date) }
        }
        Section { Button(existing == nil ? "Record Net transfer" : "Link transfer") {
            guard grossEntry.modelContext != nil, !grossEntry.isDeleted else { dismiss(); return }
            if grossEntry.jobID == nil { grossEntry.jobID = UUID() }
            if let existing {
                // A standalone transfer may have been marked as a booking's payment; that mark follows it to the job.
                if let old = existing.jobID, let job = grossEntry.jobID, old != job {
                    let more = transactions.contains { $0.jobID == old && $0.id != existing.id }
                    for booking in bookedJobs {
                        if booking.paidJobID == old { booking.paidJobID = job }
                        if let restored = BookingNet.linked(expectedNet: booking.expectedNet, ignored: booking.ignoredPaymentIDs, from: old, amount: existing.amount, moreToLink: more) {
                            (booking.expectedNet, booking.ignoredPaymentIDs) = restored
                        } else if booking.ignoredPaymentIDs.contains(old) { booking.ignoredPaymentIDs = booking.ignoredPaymentIDs.map { $0 == old ? job : $0 } }
                    }
                }
                existing.jobID = grossEntry.jobID; close(); return
            }
            guard let value = Double(moneyInput: amount) else { return }
            guard !recorded else { return }     // a second tap while the sheet closes
            recorded = true
            context.insert(Transaction(title: grossEntry.title, amount: value, date: date, category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net", jobID: grossEntry.jobID)); close()
        }.frame(maxWidth: .infinity).bold().disabled(existing == nil && Double(moneyInput: amount) == nil) }
    }.numberPadDone().navigationTitle("Record Net").saveProblem($problem).toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } } } }
    private func close() { problem = BudgetEditor.saveProblem(context); if problem == nil { dismiss() } else { recorded = false } }
}

struct PlanSummary: View {
    let label: String; let value: Double; let dark: Bool
    var body: some View { VStack(alignment: .leading, spacing: 5) { Text(label).font(.caption2.bold()).opacity(0.65).lineLimit(1).minimumScaleFactor(0.6); Text(value.money).font(.headline.bold()).lineLimit(1).minimumScaleFactor(0.5) }.frame(maxWidth: .infinity, alignment: .leading).padding(12).background(dark ? Color.marginInk : Color.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 16)).foregroundStyle(dark ? Color.white : Color.marginInk) }
}

struct BudgetLineRow: View {
    let category: BudgetCategory
    /// This month, split purchases counted by part.
    let spent: Double
    @State private var editing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack { Label(category.name, systemImage: category.icon).font(.subheadline.bold()); Spacer()
                Button(category.monthlyLimit.money) { editing = true }.buttonStyle(.bordered)
                    .accessibilityLabel("\(category.name), \(category.monthlyLimit.money) planned").accessibilityHint("Edits this line") }
            ProgressView(value: min(max(spent, 0) / max(category.monthlyLimit, 1), 1)).tint(spent > category.monthlyLimit ? .marginCoral : .marginMint).accessibilityHidden(true)
            HStack { Text("Spent \(spent.money)"); Spacer(); Text("Remaining \((category.monthlyLimit-spent).money)") }.font(.caption).foregroundStyle(.secondary)
            if category.isFund { Label("Fund balance \(category.fundBalance.money) of \(category.fundTarget.money)", systemImage: "banknote.fill").font(.caption.bold()).foregroundStyle(.green) }
            if let day = category.dueDay { Text("Due on the \(day.ordinal)").font(.caption.bold()).foregroundStyle(.orange) }
        }.marginCard().sheet(isPresented: $editing) { LineEditView(line: category) }
    }
}

extension Int { var ordinal: String { let formatter = NumberFormatter(); formatter.numberStyle = .ordinal; return formatter.string(from: NSNumber(value: self)) ?? "\(self)" } }

struct ActivityView: View {
    @Environment(\.modelContext) private var context
    let day: Date
    @AppStorage("margin.bankSkippedTransactionIDs") private var skippedJSON = "[]"
    @Query private var bookedJobs: [BookedJob]
    @Query private var allocations: [NetAllocation]
    let transactions: [Transaction]
    @State private var search = ""; @State private var scope = "all"
    @State private var editing: Transaction?; @State private var problem: String?
    /// (Starting money isn't activity. It's under Bank accounts › Starting balances.)
    var filtered: [Transaction] { transactions.filter { $0.incomeKind != OpeningMoney.kind && (scope == "all" || $0.ledgerScope == scope) && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.splitParts.contains { $0.category.localizedCaseInsensitiveContains(search) }) } }
    var body: some View {
        List {
            Picker("Ledger", selection: $scope) { Text("All").tag("all"); Text("Personal").tag("personal"); Text("Business").tag("business") }.pickerStyle(.segmented).listRowBackground(Color.clear)
            ForEach(filtered) { tx in Button { editing = tx } label: { TransactionRow(tx: tx).contentShape(Rectangle()) }.buttonStyle(.plain).listRowBackground(Color.clear) }
                .onDelete(perform: delete)
        }.scrollContentBackground(.hidden).background(Color.marginCream).sheet(item: $editing) { TransactionEditView(tx: $0) }.saveProblem($problem).numberPadDone().navigationTitle("Activity").searchable(text: $search, prompt: "Search entries")
    }
    /// Deleting a bank import also skips it, so the next sync doesn't offer it again.
    private func delete(at offsets: IndexSet) {
        let removed = offsets.map { filtered[$0] }
        let imported = removed.compactMap(\.externalID)
        // Deleting a booking's payment must not make it vanish from the forecast (a paid booking with no Gross
        // expects nothing more):
        // - its only payment is gone: back to booked;
        // - its Gross is gone but Nets remain (e.g. deleting a mistyped Gross to re-enter it): back to booked for only
        //   the Net still to come, since the remaining Nets already count as received. Settled jobs stay settled.
        let removedIDs = Set(removed.map(\.id)), removedJobIDs = Set(removed.compactMap(\.jobID))
        let removedGross = Set(removed.filter { $0.isIncome && $0.incomeKind == "gross" }.compactMap(\.jobID))
        let remaining = transactions.filter { $0.isIncome && !removedIDs.contains($0.id) }
        let remainingGross = Set(remaining.filter { $0.incomeKind == "gross" }.compactMap(\.jobID))
        // - a Net left behind by an earlier Gross deletion is now gone too: what was taken off for it goes back on. First,
        //   so deleting a Gross and its Net together (handled below) doesn't also count here.
        for tx in removed where tx.isIncome && tx.incomeKind == "net" {
            guard let id = tx.jobID else { continue }
            let more = transactions.contains { $0.jobID == id && $0.id != tx.id }
            for job in bookedJobs {
                if let restored = BookingNet.linked(expectedNet: job.expectedNet, ignored: job.ignoredPaymentIDs, from: id, amount: tx.amount, moreToLink: more) { (job.expectedNet, job.ignoredPaymentIDs) = restored }
            }
        }
        for job in bookedJobs where job.status == "paid" || job.status == "settled" {
            guard let id = job.paidJobID, removedJobIDs.contains(id) else { continue }
            let netLeft = remaining.filter { $0.incomeKind == "net" && $0.jobID == id }.reduce(0) { $0 + $1.amount }
            if !remaining.contains(where: { $0.jobID == id }) { job.status = "booked"; job.paidJobID = nil }
            else if job.status == "paid", removedGross.contains(id), !remainingGross.contains(id), job.expectedNet - netLeft > 0.005 {
                // Those Nets are already counted; they must not be matched as this booking's payment either.
                (job.expectedNet, job.ignoredPaymentIDs) = BookingNet.gone(expectedNet: job.expectedNet, ignored: job.ignoredPaymentIDs, jobID: id, received: netLeft)
                job.status = "booked"; job.paidJobID = nil
            }
        }
        // A deleted job's set-aside decision goes with it (a job entered again is offered a set-aside again).
        let removedJobs = Set(removed.filter { $0.isIncome && $0.incomeKind == "gross" }.compactMap { $0.jobID?.uuidString })
        let stillThere = Set(transactions.filter { $0.isIncome && $0.incomeKind == "gross" && !removedIDs.contains($0.id) }.compactMap { $0.jobID?.uuidString })
        // Its money really moved to tax savings, though: what was set aside stays in the reserve (as a correction).
        // If the same payment is still recorded (a manual entry deleted in favor of its bank import), the set-aside
        // moves to that entry instead, so it isn't offered — and counted — again.
        var orphaned = allocations.filter { JobTaxSetAside.isDecision($0) && removedJobs.contains($0.target) && !stillThere.contains($0.target) }
        let decided = Set(allocations.filter(JobTaxSetAside.isDecision).map(\.target))
        var claimed = Set<String>()
        for setAside in orphaned where setAside.kind == AllocationKinds.grossTax {
            guard let gone = removed.first(where: { $0.jobID?.uuidString == setAside.target }),
                  let twin = transactions.first(where: { t in
                      guard t.isIncome, t.incomeKind == "gross", !removedIDs.contains(t.id), let id = t.jobID?.uuidString, !decided.contains(id), !claimed.contains(id) else { return false }
                      return abs(t.amount - gone.amount) < 0.005 && abs(t.date.timeIntervalSince(gone.date)) <= 3 * 86_400
                  }), let twinID = twin.jobID?.uuidString else { continue }
            setAside.target = twinID; claimed.insert(twinID)
            setAside.monthStart = Calendar.books.startOfMonth(for: twin.date); setAside.monthKey = Calendar.books.monthKey(for: twin.date)
            orphaned.removeAll { $0.id == setAside.id }
        }
        let kept = orphaned.filter { $0.kind == AllocationKinds.grossTax }.reduce(0) { $0 + $1.amount }
        if kept > 0 { FinanceSettings.current(in: context).taxReserveAdjustment += kept }
        orphaned.forEach(context.delete)
        BudgetEditor.deleting(removed, in: context)
        removed.forEach(context.delete); problem = BudgetEditor.saveProblem(context)
        guard problem == nil, !imported.isEmpty else { return }
        let skipped = (try? JSONDecoder().decode([String].self, from: Data(skippedJSON.utf8))) ?? []
        if let data = try? JSONEncoder().encode(Array(Set(skipped + imported)).sorted()), let value = String(data: data, encoding: .utf8) { skippedJSON = value }
    }
}

struct ReportsView: View {
    let day: Date
    let transactions: [Transaction]; let categories: [BudgetCategory]
    @Query private var allTrips: [MileageTrip]
    @Query private var bookedJobs: [BookedJob]
    @State private var scope = "all"; @State private var exportDocument: MarginXLSXDocument?; @State private var exporting = false
    private var month: [Transaction] { transactions.posted(inMonthThrough: .now) }
    private var shown: [Transaction] { month.filter { scope == "all" || $0.ledgerScope == scope } }
    private var gross: Double { month.filter { $0.incomeKind == "gross" }.reduce(0) { $0 + $1.amount } }
    private var net: Double { month.filter { $0.incomeKind == "net" }.reduce(0) { $0 + $1.amount } }
    private var businessExpense: Double { month.filter { !$0.isIncome && $0.ledgerScope == "business" }.reduce(0) { $0 + $1.amount } }
    private var personalExpense: Double { month.filter { !$0.isIncome && $0.ledgerScope == "personal" }.reduce(0) { $0 + $1.amount } }
    private var year: Int { Calendar.books.component(.year, from: .now) }
    private var postedEntries: [LedgerEntry] { transactions.ledgerEntries.posted(through: .now) }
    private var trips: [MileageEntry] { allTrips.entries(bookings: bookedJobs).driven(through: .now) }
    private var yearJobs: [JobSummary] { JobProfit.summaries(entries: postedEntries, trips: trips, year: year) }
    private var scheduleC: ScheduleCReport { ScheduleC.report(entries: postedEntries, trips: trips, year: year) }
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            Text("Reports").font(.largeTitle.bold())
            Text("Business and personal money stay visible without being mixed together.").foregroundStyle(.secondary)
            HStack(spacing: 10) { ReportMetric(label: "GROSS", value: gross); ReportMetric(label: "NET", value: net) }
            HStack(spacing: 10) { ReportMetric(label: "BUSINESS SPEND", value: businessExpense); ReportMetric(label: "PERSONAL SPEND", value: personalExpense) }
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("Retained in business", value: (gross - businessExpense - net).money)
                LabeledContent("Personal margin", value: (net - personalExpense).money)
            }.font(.headline).marginCard()
            NavigationLink { MonthCloseView() } label: { Label("Month-end close", systemImage: "checklist") }.buttonStyle(.bordered)
            NavigationLink { JobQuoteView() } label: { Label("Quote a job", systemImage: "function") }.buttonStyle(.bordered)
            NavigationLink { MileageView() } label: { Label("Mileage", systemImage: "car.fill") }.buttonStyle(.bordered).accessibilityIdentifier("mileage")
            YearSoFarCard(year: year, summary: YearSoFar(postedEntries, year: year))
            JobProfitCard(year: year, jobs: yearJobs, scheduleC: scheduleC)
            IncomeByTypeCard(year: year, totals: IncomeTypes.totals(postedEntries.filter { Calendar.books.component(.year, from: $0.date) == year }))
            Picker("Ledger", selection: $scope) { Text("All").tag("all"); Text("Personal").tag("personal"); Text("Business").tag("business") }.pickerStyle(.segmented)
            ForEach(shown) { TransactionRow(tx: $0) }
            Button { exportDocument = MarginXLSXDocument(transactions: transactions, categories: categories, trips: allTrips, bookings: bookedJobs); exporting = true } label: { Label("Export Excel (.xlsx)", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity).padding(5) }.buttonStyle(.borderedProminent).tint(.marginInk)
            Text("Exports Summary, Income & Jobs, Expenses, Budget, and Category Totals for this month, plus Job Profit, Mileage and a Schedule C summary for the year.").font(.caption).foregroundStyle(.secondary)
        }.padding() }.background(Color.marginCream.ignoresSafeArea()).navigationBarHidden(true)
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: MarginXLSXDocument.contentType, defaultFilename: "Stabilis-Monthly-Report") { _ in }
    }
}

/// January 1 to December 31: what came in and where it went, so far.
struct YearSoFarCard: View {
    let year: Int; let summary: YearSoFar
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(String(year)) so far").font(.headline)
            Text("Everything dated January 1 to December 31, \(String(year)).").font(.caption).foregroundStyle(.secondary)
            if summary.isEmpty { Text("Nothing recorded for \(String(year)) yet.").font(.subheadline).foregroundStyle(.secondary) }
            else {
                LabeledContent("Earned by the business", value: summary.earned.money)
                LabeledContent("Business expenses", value: summary.businessCosts.money)
                LabeledContent("Paid to yourself", value: summary.paidYourself.money)
                LabeledContent("Personal spending", value: summary.personalSpending.money)
                lines("Personal spending by category", summary.personal)
                lines("Business expenses by category", summary.business)
            }
        }.font(.subheadline).marginCard()
    }
    @ViewBuilder private func lines(_ title: String, _ rows: [YearSoFar.Line]) -> some View {
        if !rows.isEmpty {
            DisclosureGroup(title) { ForEach(rows) { LabeledContent($0.name, value: $0.amount.money).padding(.vertical, 2) } }.tint(.primary)
        }
    }
}

/// This year's Gross by what it was for, once any of it has a type.
struct IncomeByTypeCard: View {
    let year: Int; let totals: [(type: String, amount: Double)]
    var body: some View {
        if !totals.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Income by type · \(String(year))").font(.headline)
                ForEach(totals, id: \.type) { LabeledContent($0.type == IncomeTypes.unsorted ? "No type yet" : $0.type, value: $0.amount.money).font(.subheadline) }
            }.marginCard()
        }
    }
}

/// This year's per-job economics and a Schedule C preview.
struct JobProfitCard: View {
    let year: Int; let jobs: [JobSummary]; let scheduleC: ScheduleCReport
    var body: some View {
        let totals = JobProfit.totals(jobs)
        VStack(alignment: .leading, spacing: 10) {
            Text("Job profit · \(String(year))").font(.headline)
            if jobs.isEmpty {
                Text("When a job pays, tag its business expenses to it (Add › Business › For job) to see what each one really earned.").font(.subheadline).foregroundStyle(.secondary)
            } else {
                HStack { ReportMetric(label: "AVG PROFIT / JOB", value: totals.averageProfit); ReportMetric(label: "JOB EXPENSES", value: totals.expenses) }
                if totals.mileage > 0 { Text("Profit is also after \(totals.mileage.money) of mileage, a deduction rather than cash spent.").font(.caption).foregroundStyle(.secondary) }
                if let best = totals.best { Text("Most profitable: \(best.title), \(best.profit.money)\(best.margin.map { " (\($0.wholePercent))" } ?? "")").font(.subheadline) }
                ForEach(jobs.prefix(5)) { job in
                    HStack { VStack(alignment: .leading) { Text(job.title).font(.subheadline.bold()); Text(job.date.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary) }
                        Spacer(); VStack(alignment: .trailing) { Text(job.profit.money).font(.subheadline.bold()); Text("of \(job.gross.money)").font(.caption).foregroundStyle(.secondary) } }
                }
            }
            Divider()
            LabeledContent("Schedule C net profit (YTD)", value: scheduleC.netProfit.money).font(.subheadline.bold())
            Text("Gross receipts \(scheduleC.grossReceipts.money) minus \(scheduleC.totalExpenses.money) deductible business expenses\(scheduleC.lines.first { $0.line == ScheduleC.carLine.line }.map { ", including \($0.amount.money) for mileage" } ?? ""). A starting point for your tax preparer, not tax advice.").font(.caption).foregroundStyle(.secondary)
        }.marginCard()
    }
}

struct ReportMetric: View { let label: String; let value: Double; var body: some View { VStack(alignment: .leading, spacing: 5) { Text(label).font(.caption2.bold()).foregroundStyle(.secondary); Text(value.money).font(.title3.bold()) }.frame(maxWidth: .infinity, alignment: .leading).marginCard() } }

struct TransactionRow: View {
    let tx: Transaction
    /// Refunds are stored as negative expenses and shown as money coming back.
    private var amountPrefix: String { tx.isIncome || tx.amount < 0 ? "+" : "−" }
    private var category: String { tx.splitParts.map(\.category).joined(separator: " + ") }
    /// Dated ahead: it hasn't happened, and counts from its day.
    private var isScheduled: Bool { tx.date >= Calendar.books.endOfDay(for: .now) }
    private var detail: String {
        let day = tx.date.formatted(Calendar.books.isDate(tx.date, equalTo: .now, toGranularity: .year) ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
        return "\(isScheduled ? "Scheduled for " : "")\(day) · \(tx.ledgerScope.capitalized) · \(tx.incomeKind.map { $0.capitalized + (IncomeTypes.all.contains(tx.category) ? " · \(tx.category)" : "") } ?? (tx.amount < 0 ? "Refund · \(category)" : category))"
    }
    var body: some View { HStack(spacing: 13) {
        Image(systemName: tx.isIncome ? "arrow.down.left" : "arrow.up.right").frame(width: 38, height: 38).background(tx.isIncome && !isScheduled ? Color.marginLime.opacity(0.55) : Color.black.opacity(0.05), in: Circle()).accessibilityHidden(true)
        VStack(alignment: .leading) { Text(tx.title).font(.subheadline.bold()); Text(detail).font(.caption).foregroundStyle(.secondary) }
        Spacer(); Text(amountPrefix + abs(tx.amount).moneyExact).font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.7).layoutPriority(1).foregroundStyle(isScheduled ? Color.secondary : tx.isIncome ? Color.green : Color.primary)
    }.padding(.vertical, 5).accessibilityElement(children: .combine) }
}

struct AddEntryView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    @Query private var categories: [BudgetCategory]
    @State private var saveError: String?
    @State private var saved = false
    let transactions: [Transaction]
    /// Starts the expense form filled in (a paused purchase that's now being bought).
    struct Prefill { var title: String; var amount: Double; var category: String? }
    var prefill: Prefill? = nil
    /// Called once the entry is safely saved.
    var onSaved: () -> Void = {}
    @Query private var rules: [MerchantRule]; @Query private var lineChanges: [LineChange]
    @State private var type = 0
    @State private var jobID: UUID?
    /// Set once the person picks a category themselves, so a remembered one never overrides their choice.
    @State private var categoryPicked = false
    @State private var title = ""; @State private var amount = ""; @State private var date = Date(); @State private var category = ""; @State private var essential = true; @State private var scope = "personal"
    @State private var split = SplitDraft()
    @State private var incomeType = IncomeTypes.unsorted
    @State private var gross = ""; @State private var grossDate = Date(); @State private var net = ""; @State private var netDate = Date()
    private var personalCategoryNames: [String] { categories.inPlanOrder.map(\.name) }
    private var categoryOptions: [String] { scope == "business" ? businessCategoryNames : personalCategoryNames }
    /// Recent jobs a business expense can be charged to, for per-job profit.
    private var recentJobs: [Transaction] {
        let cutoff = Calendar.books.date(byAdding: .day, value: -120, to: .now) ?? .distantPast
        return transactions.filter { $0.isIncome && $0.incomeKind == "gross" && $0.jobID != nil && $0.date >= cutoff }.sorted { $0.date > $1.date }
    }
    private var hasTitle: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// A typed Net that can't be parsed must block saving rather than be silently dropped.
    private var netIsValid: Bool { net.trimmingCharacters(in: .whitespaces).isEmpty || Double(moneyInput: net) != nil }
    private var canSave: Bool { hasTitle && (type == 0 ? Double(moneyInput: amount) != nil && categoryOptions.contains(category) && split.isValid(total: Double(moneyInput: amount), main: category) : Double(moneyInput: gross) != nil && netIsValid) }
    var body: some View { NavigationStack { Form {
        if prefill == nil { Picker("Type", selection: $type) { Text("Expense").tag(0); Text("Job income").tag(1) }.pickerStyle(.segmented) }
        if type == 0 {
            Section("Expense") { TextField("Merchant or description", text: $title); TextField("Amount", text: $amount).keyboardType(.decimalPad); DatePicker("Date", selection: $date, displayedComponents: .date) }
            Section("Ledger") {
                Picker("Account", selection: $scope) { Text("Personal").tag("personal"); Text("Business").tag("business") }.pickerStyle(.segmented)
                if categoryOptions.isEmpty {
                    Text("Your categories will appear when your existing budget syncs. If you’re starting fresh, choose a starter budget to log this expense.").font(.caption)
                    Button("Use the starter budget") { StarterBudget.insert(into: context) }
                } else {
                    Picker("Category", selection: Binding(get: { category }, set: { category = $0; categoryPicked = true })) { ForEach(categoryOptions, id: \.self) { Text($0).tag($0) } }.accessibilityIdentifier("category")
                    SplitEditor(draft: $split, total: Double(moneyInput: amount), main: category, options: categoryOptions)
                }
                if scope == "personal" { Toggle("This was necessary", isOn: $essential) }
                if scope == "business", !recentJobs.isEmpty {
                    Picker("For job", selection: $jobID) {
                        Text("Not tied to a job").tag(UUID?.none)
                        ForEach(recentJobs) { job in Text("\(job.title) · \(job.date.formatted(date: .abbreviated, time: .omitted))").tag(job.jobID) }
                    }
                }
            }
        } else {
            Section("Job") { TextField("Job name", text: $title); IncomeTypePicker(type: $incomeType); TextField("Gross received by business", text: $gross).keyboardType(.decimalPad); DatePicker("Date received", selection: $grossDate, displayedComponents: .date) }
            Section("Net transfer — optional") { Text("Leave this blank if the money has not moved into your personal account yet.").font(.caption).foregroundStyle(.secondary); TextField("Amount transferred personal", text: $net).keyboardType(.decimalPad); DatePicker("Transfer date", selection: $netDate, displayedComponents: .date) }
        }
        Section { Button("Save entry") { saveEntry() }.frame(maxWidth: .infinity).bold().disabled(!canSave) }
    }.keepsSplitFieldInView().numberPadDone().navigationTitle(type == 0 ? "Add expense" : "Log job income").toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .onAppear {
            if let prefill, title.isEmpty, amount.isEmpty {
                title = prefill.title; amount = String(format: "%.2f", prefill.amount)
                if let wanted = prefill.category, personalCategoryNames.contains(wanted) { category = wanted; categoryPicked = true }
            }
            resetCategoryIfNeeded()
        }.onChange(of: scope) { split = SplitDraft(); resetCategoryIfNeeded(); applyRememberedCategory() }
        .onChange(of: personalCategoryNames) {
            // The one picked may have a new name, from another device.
            if scope == "personal", !personalCategoryNames.contains(category), let now = lineChanges.history().current(category, renamesOnly: true), personalCategoryNames.contains(now) { category = now }
            resetCategoryIfNeeded(); applyRememberedCategory()
        }
        .onChange(of: title) { applyRememberedCategory() }
        .alert("Couldn’t save entry", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK") { saveError = nil }
        } message: { Text(saveError ?? "") }
    } }
    /// Keeps the category valid for the chosen ledger, so a business expense can't be saved as "Groceries".
    /// A category the app had to replace (switching ledgers) isn't the person's choice any more.
    private func resetCategoryIfNeeded() { if !categoryOptions.contains(category) { category = categoryOptions.first ?? ""; categoryPicked = false } }
    /// "Safeway" → the category last used for Safeway in this ledger, unless the person already chose one.
    private func applyRememberedCategory() {
        guard type == 0, !categoryPicked, !split.isSplit, let remembered = MerchantRules.category(for: title, scope: scope, rules: rules.map(\.info), options: categoryOptions) else { return }
        category = remembered
    }
    private func saveEntry() {
        guard canSave, !saved else { return }       // a second tap while the sheet closes isn't a second entry
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Commit this entry and its learned rule together. A failed save can be retried
        // without leaving duplicate pending inserts in the app's shared context.
        let writer = ModelContext(context.container)
        writer.autosaveEnabled = false
        do {
            if type == 0, let value = Double(moneyInput: amount) {
                let entry = Transaction(title: name, amount: value, date: date, category: category, isEssential: scope == "personal" ? essential : true, ledgerScope: scope, jobID: scope == "business" ? jobID : nil)
                entry.splitsJSON = split.stored(scope: scope, isRefund: false)
                writer.insert(entry)
                // A split purchase says nothing about where the next one belongs.
                if !split.isSplit { MerchantRule.learn(title: name, scope: scope, category: category, rules: try writer.fetch(FetchDescriptor<MerchantRule>()), in: writer) }
            } else if let grossValue = Double(moneyInput: gross) {
                let jobID = UUID()
                writer.insert(Transaction(title: name, amount: grossValue, date: grossDate, category: incomeType, isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: jobID))
                if let netValue = Double(moneyInput: net) { writer.insert(Transaction(title: name, amount: netValue, date: netDate, category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net", jobID: jobID)) }
            }
            try writer.save()
            saved = true
            onSaved()
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
