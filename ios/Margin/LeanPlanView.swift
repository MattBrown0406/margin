import SwiftUI
import SwiftData

/// Which lines to trim, and by how much, to make received money go further. Suggests only: the plan changes when the
/// person confirms, and the earlier amounts can be put back.
struct LeanPlanView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Transaction.date, order: .reverse) private var transactions: [Transaction]
    @Query private var categories: [BudgetCategory]
    @Query private var bookedJobs: [BookedJob]
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var lineChanges: [LineChange]
    @Query private var settingsList: [FinanceSettings]
    @Query private var trips: [MileageTrip]
    @State private var confirming = false
    @State private var restoring = false
    @State private var error: String?

    private var taxLine: String { FinanceSettings.pick(settingsList)?.taxLineName ?? "Tax reserve" }
    private func isTax(_ line: BudgetCategory) -> Bool { line.name.caseInsensitiveCompare(taxLine) == .orderedSame }
    private var waiting: [BudgetCategory] { categories.filter { $0.canWait && !isTax($0) }.sorted { ($0.waitOrder, $0.name) < ($1.waitOrder, $1.name) } }
    private func monthName(_ date: Date) -> String { date.formatted(.dateTime.month(.wide)) }

    /// This month's part of a line that's already gone: paid or spent, or for a fund, already put in it.
    private func used(_ line: BudgetCategory, entries: [LedgerEntry], spent: [String: Double]) -> Double {
        if line.isFund {
            return NetAssignment.assignedThisMonth(allocations).filter { $0.kind == AllocationTarget.Kind.fund.rawValue && $0.target == line.name }.reduce(0) { $0 + $1.amount }
        }
        if let day = line.dueDay { return BillPayments.paid(line.name, dueDay: day, planned: line.monthlyLimit, in: .now, entries: entries, now: .now) }
        return spent[line.name] ?? 0
    }

    var body: some View {
        let _ = lineChanges.count     // a deleted line's plan may arrive from iCloud after the deletion
        let facts = MoneyFacts(transactions: transactions, categories: categories, bookedJobs: bookedJobs, allocations: allocations, taxPayments: taxPayments, trips: trips, settings: FinanceSettings.pick(settingsList))
        // The first month money already received doesn't fully cover. Booked work is mentioned but never counted.
        let short = facts.tracksPay ? CashFlowForecast.firstUncovered(facts.forecast) : nil, waiting = waiting
        let spent = facts.entries.personalSpendingThisMonth(through: .now)
        let everyday = categories.filter(\.isFlexible), everydayLeft = max(0, everyday.reduce(0) { $0 + $1.monthlyLimit - (spent[$1.name] ?? 0) })
        let suggestion = short.map { month in
            LeanPlan.suggest(short: month.stillNeeded, monthsAway: Calendar.books.monthsBetween(.now, month.monthStart),
                             lines: waiting.enumerated().map { LeanLine(id: $0.element.id, name: $0.element.name, planned: $0.element.monthlyLimit, used: used($0.element, entries: facts.entries, spent: spent), order: $0.offset, isEveryday: $0.element.isFlexible) }, everydayLeft: everydayLeft)
        }
        let trimmed = categories.filter { LeanPlan.canRestore(current: $0.monthlyLimit, trimmed: $0.leanTrimmedLimit, original: $0.leanOriginalLimit) }
        List {
            Section {
                if let short {
                    let booked = CashFlowForecast.booked(facts.forecast.filter { $0.monthStart <= short.monthStart })
                    Label(facts.coverage.headline(now: .now), systemImage: "calendar").font(.headline)
                    Text("\(monthName(short.monthStart)) needs \(short.stillNeeded.money) more. If work is slow, here’s what could wait.").font(.subheadline).foregroundStyle(.secondary)
                    if booked > 0.005 {
                        Text("Booked, not received yet: \(booked.money) by the end of \(monthName(short.monthStart)). \(short.cumulativeIfPaid >= -0.005 ? "If it pays on time, nothing needs to wait." : "It isn’t counted here.")").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else if facts.tracksPay, facts.planned > 0 {
                    Label("What you’ve received covers your plan for the next six months.", systemImage: "checkmark.seal.fill").font(.headline).foregroundStyle(.green)
                    Text("Nothing needs trimming. You can still mark what could wait, so it’s ready if you need it.").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Label(facts.planned > 0 ? "Record a Net transfer to see how far it goes." : "Add a budget to see how far your pay goes.", systemImage: "calendar").font(.headline)
                    Text("Until then you can mark what could wait, so it’s ready if you need it.").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if let short, let suggestion {
                Section {
                    if waiting.isEmpty { Text("Mark a line below that could wait, and Stabilis will work out how much to trim.").foregroundStyle(.secondary) }
                    else if suggestion.trims.isEmpty { Text("There’s nothing left to trim in the lines that can wait: this month’s money in them is already used.").foregroundStyle(.secondary) }
                    ForEach(suggestion.trims) { trim in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(trim.name).font(.subheadline.bold())
                                Text("\(trim.planned.money) → \(trim.newAmount.money) a month\(suggestion.months > 1 ? ", saving \(trim.saves.money) by the end of \(monthName(short.monthStart))" : "")").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(); Text("−\(trim.trim.money)").bold()
                        }.accessibilityElement(children: .combine)
                    }
                    if !suggestion.trims.isEmpty {
                        if suggestion.stillShort > 0 { Text("That leaves \(suggestion.stillShort.money) for new pay to cover.").font(.subheadline).foregroundStyle(.secondary) }
                        else { Text("That covers it.").font(.subheadline).foregroundStyle(.green) }
                        Button("Use these amounts") { confirming = true }.bold().accessibilityIdentifier("applyLean")
                    }
                } header: { Text("Suggested") } footer: { if !suggestion.trims.isEmpty { Text("In your order, and only money you haven’t used yet. Nothing changes until you choose “Use these amounts”.") } }
            }
            if !trimmed.isEmpty {
                Section {
                    ForEach(trimmed) { line in LabeledContent(line.name, value: "\(line.monthlyLimit.money), was \((line.leanOriginalLimit ?? 0).money)") }
                    Button("Put these back") { restoring = true }.bold().accessibilityIdentifier("restoreLean")
                } header: { Text("Trimmed for now") } footer: { Text("Your plan uses the same amounts every month, so these stay trimmed until you put them back.") }
            }
            Section {
                ForEach(waiting) { line in HStack { Label(line.name, systemImage: line.icon); Spacer(); Text(line.monthlyLimit.money).foregroundStyle(.secondary) } }
                    .onMove { source, destination in
                        var list = waiting; list.move(fromOffsets: source, toOffset: destination)
                        for (index, line) in list.enumerated() { line.waitOrder = index + 1 }
                        save()
                    }
                    .onDelete { offsets in let gone = offsets.map { waiting[$0] }; gone.forEach { $0.canWait = false }; save() }
                let others = categories.inPlanOrder.filter { !$0.canWait && !isTax($0) }
                if !others.isEmpty {
                    Menu {
                        ForEach(others) { line in Button("\(line.name) · \(line.monthlyLimit.money)") { line.canWait = true; line.waitOrder = (waiting.map(\.waitOrder).max() ?? 0) + 1; save() } }
                    } label: { Label("Add a line that can wait", systemImage: "plus.circle.fill").fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading) }.accessibilityIdentifier("addWaiting")
                }
            } header: { Text("Can wait, first to last") } footer: { Text(waiting.count > 1 ? "The first line is trimmed first. Tap Edit, or touch and hold, to change the order." : "The first line is trimmed first.") }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("Lean-month plan").toolbar { if waiting.count > 0 { EditButton() } }
        .confirmationDialog("Change your monthly plan?", isPresented: $confirming, titleVisibility: .visible) {
            if let short, let suggestion { Button("Use these amounts") { apply(suggestion, until: short.monthStart) } }
        } message: { Text((suggestion?.trims ?? []).map { "\($0.name) \($0.planned.money) → \($0.newAmount.money)" }.joined(separator: ", ") + ". You can put them back here any time.") }
        .confirmationDialog("Put the earlier amounts back?", isPresented: $restoring, titleVisibility: .visible) {
            Button("Put them back") {
                BudgetEditor.edit(in: context) { for line in trimmed { BudgetEditor.keepPast(of: line); line.monthlyLimit = line.leanOriginalLimit ?? line.monthlyLimit; clear(line) } }
                save()
            }
        } message: { Text(trimmed.map { "\($0.name) \((($0.leanOriginalLimit ?? 0)).money)" }.joined(separator: ", ")) }
    }

    private func apply(_ suggestion: LeanSuggestion, until month: Date) {
        BudgetEditor.edit(in: context) { for trim in suggestion.trims {
            // Only the plan that was shown: skip a line that changed meanwhile on another device.
            guard let line = categories.first(where: { $0.id == trim.id }), abs(line.monthlyLimit - trim.planned) < 0.005 else { continue }
            // Trimmed twice: the amount to go back to is still the first one.
            if !LeanPlan.canRestore(current: line.monthlyLimit, trimmed: line.leanTrimmedLimit, original: line.leanOriginalLimit) { line.leanOriginalLimit = line.monthlyLimit }
            BudgetEditor.keepPast(of: line)
            line.monthlyLimit = trim.newAmount; line.leanTrimmedLimit = trim.newAmount
            line.leanUntilMonthKey = max(line.leanUntilMonthKey, Calendar.books.monthKey(for: month))
        } }
        save()
    }
    private func clear(_ line: BudgetCategory) { line.leanOriginalLimit = nil; line.leanTrimmedLimit = nil; line.leanUntilMonthKey = "" }
    private func save() { do { try BudgetEditor.save(context); error = nil } catch { self.error = "That wasn’t saved. \(BudgetEditor.tryAgain)" } }
}

/// Today, once a lean stretch is over: a reminder that some lines are still trimmed.
struct LeanRestoreCard: View {
    let categories: [BudgetCategory]
    var body: some View {
        let over = categories.filter { LeanPlan.canRestore(current: $0.monthlyLimit, trimmed: $0.leanTrimmedLimit, original: $0.leanOriginalLimit) && LeanPlan.isOver(until: $0.leanUntilMonthKey, now: .now) }
        if !over.isEmpty {
            NavigationLink { LeanPlanView() } label: {
                HStack(spacing: 13) {
                    Image(systemName: "arrow.uturn.backward.circle.fill").frame(width: 42, height: 42).background(Color.marginLime.opacity(0.5), in: RoundedRectangle(cornerRadius: 13))
                    VStack(alignment: .leading, spacing: 3) { Text("Put trimmed lines back?").font(.headline); Text("\(over.map(\.name).joined(separator: ", ")): the lean stretch has passed").font(.caption).foregroundStyle(.secondary) }
                    Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }.marginCard()
            }.buttonStyle(.plain)
        }
    }
}
