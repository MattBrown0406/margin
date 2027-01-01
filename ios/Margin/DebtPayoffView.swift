import SwiftUI
import SwiftData
import Charts

/// Debt payoff: one fixed monthly amount for debt. Every debt gets its minimum, the rest goes to the debt the chosen
/// strategy puts first, and each paid-off debt's payment rolls into the next one.
struct DebtPayoffView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Debt.createdAt) private var debts: [Debt]
    @Query private var settingsList: [FinanceSettings]

    var body: some View {
        Group {
            if let settings = FinanceSettings.pick(settingsList) { DebtPayoffList(settings: settings, debts: debts) } else { ProgressView() }
        }
        .numberPadDone().navigationTitle("Debt payoff")
        .task { _ = FinanceSettings.current(in: context) }
    }
}

/// The month a 1-based plan month falls in (month 1 is this month).
func payoffDate(_ month: Int, from now: Date = .now) -> Date {
    Calendar.books.date(byAdding: .month, value: month - 1, to: Calendar.books.startOfMonth(for: now)) ?? now
}

private struct DebtPayoffList: View {
    @Environment(\.modelContext) private var context
    @Bindable var settings: FinanceSettings
    let debts: [Debt]
    @Query private var categories: [BudgetCategory]
    @Query private var lineChanges: [LineChange]
    @State private var editing: Debt?
    @State private var adding = false
    @State private var paying: Debt?
    @State private var showSchedule = false

    private var active: [Debt] { debts.filter { $0.balance > 0.005 } }
    /// All debts, paid-off ones included: their minimums keep rolling into the debts still owed.
    private var comparison: DebtPayoff.Comparison {
        // Planned in the fixed order on screen (ranks from `ordered`), so the plan and the list always agree.
        let rank = Dictionary(ordered.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        let infos = debts.map { debt -> DebtInfo in var info = debt.info; info.customRank = rank[debt.id] ?? Int.max; return info }
        return DebtPayoff.compare(infos, strategy: .custom, extra: settings.extraDebtPayment)
    }
    /// What the saved order is for: the strategy and every debt (paid-off ones stay listed, so paying one off keeps it).
    private var orderKey: String { settings.debtStrategy + "|" + debts.map(\.id.uuidString).sorted().joined(separator: ",") }
    /// Unpaid debts in payoff order: the person's own order, or the strategy's order as fixed when it was chosen
    /// (or when debts were added or removed) — never re-sorted by balances that payments have changed since.
    private var ordered: [Debt] {
        let byID = Dictionary(active.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if settings.strategy == .custom { return PayoffStrategy.custom.order(active.map(\.info)).compactMap { byID[$0.id] } }
        let saved = settings.debtOrderKey == orderKey ? settings.debtOrderIDs.compactMap(UUID.init(uuidString:)) : settings.strategy.order(active.map(\.info)).map(\.id)
        let known = saved.compactMap { byID[$0] }
        return known + settings.strategy.order(active.filter { !saved.contains($0.id) }.map(\.info)).compactMap { byID[$0.id] }
    }
    private func lockOrder() {
        guard settings.strategy != .custom, settings.debtOrderKey != orderKey else { return }
        settings.debtOrderIDs = settings.strategy.order(active.map(\.info)).map(\.id.uuidString)
        settings.debtOrderKey = orderKey
        try? context.save()
    }
    /// The plan's debt line, followed if the person renames it.
    private var planLine: BudgetCategory? {
        let name = lineChanges.history().lineNow(for: BudgetEditor.debtLineName, live: Set(categories.map(\.name)), renamesOnly: true)
        return categories.first { $0.name == name }
    }

    var body: some View {
        let comparison = comparison, plan = comparison.plan, ordered = ordered
        List {
            if active.isEmpty {
                Section {
                    ContentUnavailableView(debts.isEmpty ? "No debts added" : "Debt free", systemImage: debts.isEmpty ? "creditcard" : "party.popper.fill",
                                           description: Text(debts.isEmpty ? "Add each card and loan with its balance, rate, and minimum payment to see your payoff date." : "Every debt in your plan is paid off."))
                }
            } else {
                summary(comparison)
                Section {
                    Picker("Pay off first", selection: Binding(get: { settings.strategy }, set: { choose($0) })) {
                        ForEach(PayoffStrategy.allCases) { Text($0.title).tag($0) }
                    }
                    Text(settings.strategy.detail).font(.caption).foregroundStyle(.secondary)
                    MoneyField(title: "Extra each month", value: $settings.extraDebtPayment)
                    LabeledContent("Monthly debt payment", value: plan.monthlyBudget.money).bold()
                } header: { Text("Plan") } footer: { Text("This total stays the same every month. When a debt is paid off, its payment moves to the next debt instead of going back into your budget.") }

                Section {
                    ForEach(Array(ordered.enumerated()), id: \.element.id) { index, debt in
                        let outcome = plan.outcomes.first { $0.id == debt.id }
                        // The debt getting the extra: this month's, or next month's once this month is already paid.
                        Button { editing = debt } label: { DebtRow(debt: debt, position: index + 1, outcome: outcome, isFocus: plan.months.prefix(2).first(where: { $0.focus != nil })?.focus == debt.id) }
                            .buttonStyle(.plain)
                            .swipeActions { Button("Payment") { paying = debt }.tint(.marginInk) }
                            .contextMenu { Button("Record a payment") { paying = debt } }
                    }
                    .onMove(perform: settings.strategy == .custom ? move : nil)
                } header: {
                    HStack { Text("Payoff order"); Spacer(); if settings.strategy == .custom { EditButton().font(.caption.bold()) } }
                } footer: { Text(settings.strategy == .custom ? "Tap a debt to edit it; swipe to record a payment. Month 1 is this month."
                                  : "The order is set when you choose a strategy or add a debt, so paying debts down never reshuffles it. Tap a debt to edit it; swipe to record a payment. Month 1 is this month.") }

                if !plan.minimumBelowInterest.isEmpty {
                    Section { Label("\(plan.minimumBelowInterest.joined(separator: ", ")): the minimum doesn’t cover the interest, so the balance grows unless extra money reaches it.", systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(Color.marginCoral) }
                }
                chart(comparison)
                Section {
                    DisclosureGroup("Month by month", isExpanded: $showSchedule) {
                        ForEach(plan.months.prefix(36), id: \.index) { month in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(payoffDate(month.index).formatted(.dateTime.month(.abbreviated).year())).font(.subheadline.bold())
                                    Text(month.focus.flatMap { id in debts.first { $0.id == id }?.name }.map { "Extra to \($0)" }
                                         ?? (month.payments.values.reduce(0, +) < 0.005 ? "Already paid" : "Minimums")).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                VStack(alignment: .trailing) { Text(month.payments.values.reduce(0, +).money).font(.subheadline.bold()); Text("\(month.remainingBalance.money) left").font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                        if plan.months.count > 36 { Text("…and \(plan.months.count - 36) more months.").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                Section {
                    if let line = planLine, abs(line.monthlyLimit - plan.monthlyBudget) < 0.5 {
                        Label("Your plan’s \(line.name) line matches this payment.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button(planLine == nil ? "Add \(plan.monthlyBudget.money) to my monthly plan" : "Update my plan’s \(planLine?.name ?? "") to \(plan.monthlyBudget.money)") { putInPlan(plan.monthlyBudget) }
                    }
                } footer: { Text("Keeps your budget and safe-to-spend honest about the money going to debt.") }
            }
            Section { Button { adding = true } label: { Label("Add a debt", systemImage: "plus.circle.fill") } }
            let paidOff = debts.filter { $0.balance <= 0.005 }
            if !paidOff.isEmpty {
                Section {
                    ForEach(paidOff) { debt in
                        Button { editing = debt } label: { HStack { Label(debt.name, systemImage: "checkmark.seal.fill").foregroundStyle(.green); Spacer(); Text("+\(debt.minimumPayment.money)/mo rolling").font(.caption).foregroundStyle(.secondary) } }
                    }
                } header: { Text("Paid off") } footer: { Text("A paid-off debt’s payment keeps going to the debts still owed. Delete it here to stop that.") }
            }
        }
        .sheet(isPresented: $adding) { DebtEditView(debt: nil, nextRank: (debts.map(\.customRank).max() ?? -1) + 1) {} }
        // Changing a balance, rate, or minimum re-sets the strategy's order (payments never do).
        .sheet(item: $editing) { DebtEditView(debt: $0, nextRank: 0) { settings.debtOrderKey = ""; lockOrder() } }
        .sheet(item: $paying) { debt in DebtPaymentView(debt: debt, planLine: planLine, suggested: comparison.plan.months.first?.payments[debt.id] ?? 0) }
        .task { lockOrder() }
        .onChange(of: orderKey) { lockOrder() }
        .onChange(of: settings.debtOrderKey) { lockOrder() }   // cleared elsewhere (linking a debt to the bank)
    }

    @ViewBuilder private func summary(_ comparison: DebtPayoff.Comparison) -> some View {
        let plan = comparison.plan
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("DEBT FREE").font(.caption.bold()).foregroundStyle(.secondary)
                if let months = plan.monthsToDebtFree {
                    Text(payoffDate(months).formatted(.dateTime.month(.wide).year())).font(.system(size: 34, weight: .bold, design: .rounded))
                    Text("\(months) month\(months == 1 ? "" : "s") · \(plan.totalInterest.money) interest · \(active.reduce(0) { $0 + $1.balance }.money) owed today").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Text("Not within 50 years").font(.title.bold()).foregroundStyle(Color.marginCoral)
                    Text("The monthly payment doesn’t outpace the interest. Add an extra amount each month.").font(.subheadline).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 4)
            if plan.monthsToDebtFree != nil {
                if let saved = comparison.interestSaved, let months = comparison.monthsSaved {
                    if saved > 0.5 || months > 0 { Label("Saves \(saved.money) in interest and \(months) month\(months == 1 ? "" : "s") versus paying only minimums.", systemImage: "arrow.down.right.circle.fill").font(.subheadline).foregroundStyle(.green) }
                } else {
                    Label("Paying only the minimums would never clear these debts.", systemImage: "arrow.down.right.circle.fill").font(.subheadline).foregroundStyle(.green)
                }
            }
        }
    }

    @ViewBuilder private func chart(_ comparison: DebtPayoff.Comparison) -> some View {
        let horizon = min(max(comparison.plan.months.count, 12) * 2, 360)
        let points = comparison.plan.months.prefix(horizon).map { BalancePoint(series: "This plan", month: $0.index, balance: $0.remainingBalance) }
            + comparison.minimumsOnly.months.prefix(horizon).map { BalancePoint(series: "Minimums only", month: $0.index, balance: $0.remainingBalance) }
        if points.count > 1 {
            Section("Balance over time") {
                Chart(points) { point in
                    LineMark(x: .value("Month", point.month), y: .value("Owed", point.balance)).foregroundStyle(by: .value("Plan", point.series))
                }
                .chartForegroundStyleScale(["This plan": Color.marginInk, "Minimums only": Color.marginCoral])
                .chartXAxisLabel("Months").frame(height: 180)
            }
        }
    }

    private func choose(_ strategy: PayoffStrategy) {
        // Starting a custom order from the order on screen, so nothing jumps — but only the first time: an order the
        // person already dragged into place is kept when they switch back to it.
        if strategy == .custom, settings.strategy != .custom, !settings.hasCustomDebtOrder {
            rank(ordered)
            settings.hasCustomDebtOrder = true
        }
        settings.debtStrategy = strategy.rawValue
        try? context.save()
    }
    private func move(from source: IndexSet, to destination: Int) {
        var list = ordered; list.move(fromOffsets: source, toOffset: destination)
        rank(list); settings.hasCustomDebtOrder = true
        try? context.save()
    }
    /// Ranks unpaid debts in this order and paid-off ones after them, so no two ever share a rank.
    private func rank(_ list: [Debt]) {
        for (index, debt) in list.enumerated() { debt.customRank = index }
        for (offset, debt) in debts.filter({ $0.balance <= 0.005 }).enumerated() { debt.customRank = list.count + offset }
    }
    private func putInPlan(_ amount: Double) {
        BudgetEditor.edit(in: context) { if let line = planLine { BudgetEditor.keepPast(of: line); line.monthlyLimit = amount }
        else {
            let line = BudgetCategory(name: BudgetEditor.debtLineName, icon: "creditcard.fill", monthlyLimit: amount, colorHex: "6D597A", isFlexible: false, groupName: "Debt")
            line.addedByHand = true
            context.insert(line); BudgetEditor.takeName(line.name, in: context); BudgetEditor.startPlan(of: line, in: context)
            BudgetEditor.apply(PlanOrder.placingLast(line.id, in: (categories + [line]).map(\.place)), to: categories + [line])
        } }
        try? BudgetEditor.save(context)
    }
}

private struct BalancePoint: Identifiable {
    var series: String; var month: Int; var balance: Double
    var id: String { "\(series)-\(month)" }
}

private struct DebtRow: View {
    let debt: Debt; let position: Int; let outcome: DebtPayoffPlan.Outcome?; let isFocus: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(position)").font(.caption.bold()).frame(width: 24, height: 24).background(isFocus ? Color.marginLime : Color.black.opacity(0.06), in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(debt.name).font(.subheadline.bold())
                Text("\(debt.apr.formatted(.number.precision(.fractionLength(0...2))))% · \(debt.minimumPayment.money) minimum\(debt.linkedAccountID != nil ? " · follows bank" : "")").font(.caption).foregroundStyle(.secondary)
                if let outcome {
                    Text(outcome.payoffMonth.map { "Paid off \(payoffDate($0).formatted(.dateTime.month(.abbreviated).year())) · \(outcome.interestPaid.money) interest" } ?? "Not paid off within 50 years")
                        .font(.caption).foregroundStyle(outcome.payoffMonth == nil ? Color.marginCoral : .secondary)
                }
                if isFocus { Text("Getting the extra money now").font(.caption2.bold()).foregroundStyle(.green) }
            }
            Spacer()
            Text(debt.balance.money).font(.subheadline.bold())
        }.contentShape(Rectangle())
    }
}

private struct DebtEditView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    let debt: Debt?; let nextRank: Int
    /// Called when an existing debt's balance, rate, or minimum changed.
    let onFiguresChanged: () -> Void
    @State private var name = ""; @State private var kind = "card"; @State private var balance = ""; @State private var apr = ""; @State private var minimum = ""
    @State private var confirmDelete = false
    /// What the debt had when the sheet opened.
    @State private var shown: Fields?
    @State private var recorded = false; @State private var problem: String?

    private struct Fields: Equatable {
        var name: String, kind: String, balance: String, apr: String, minimum: String
        init(_ debt: Debt) {
            name = debt.name; kind = debt.kind; balance = String(format: "%.2f", debt.balance)
            apr = debt.apr.formatted(.number.precision(.fractionLength(0...3)).grouping(.never)); minimum = String(format: "%.2f", debt.minimumPayment)
        }
    }

    /// A balance may be 0 (paid off); a rate is 0–100%; a minimum may be 0.
    private func amountOrZero(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? 0 : planningNumber(trimmed)
    }
    private var rate: Double? { let t = apr.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%", with: "").replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: "."); return t.isEmpty ? 0 : Double(t).flatMap { (0...100).contains($0) ? $0 : nil } }
    private var canSave: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty && amountOrZero(balance) != nil && rate != nil && amountOrZero(minimum) != nil }

    /// iCloud can take this record away while the sheet is open; reading it then could crash.
    var body: some View {
        if let debt, debt.modelContext == nil || debt.isDeleted { Color.clear.onAppear { dismiss() } } else { form }
    }
    private var form: some View { NavigationStack { Form {
        Section {
            TextField("Name (e.g. Chase Visa)", text: $name)
            Picker("Type", selection: $kind) { Text("Credit card").tag("card"); Text("Loan").tag("loan"); Text("Other").tag("other") }
            LabeledContent("Balance") { TextField("0", text: $balance).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
            LabeledContent("Interest rate (APR %)") { TextField("0", text: $apr).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
            LabeledContent("Minimum payment") { TextField("0", text: $minimum).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
        } footer: { Text("Find these on your latest statement. Use the purchase APR for cards.") }
        if debt != nil { Section { Button("Delete debt", role: .destructive) { confirmDelete = true } } }
    }.numberPadDone().navigationTitle(debt == nil ? "Add debt" : "Edit debt").saveProblem($problem)
     .onAppear {
        guard let debt else { return }
        guard shown == nil else { return }
        let now = Fields(debt); shown = now
        name = now.name; kind = now.kind; balance = now.balance; apr = now.apr; minimum = now.minimum
     }
     .confirmationDialog("Delete \(debt?.name ?? "debt")?", isPresented: $confirmDelete, titleVisibility: .visible) {
        Button("Delete", role: .destructive) { if let debt { context.delete(debt) }; close() }
     }
     .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(!canSave) }
     } } }

    private func save() {
        if let debt, debt.modelContext == nil || debt.isDeleted { dismiss(); return }
        // Fields the person left alone take what the debt has now: a payment, or the bank, may have changed it while this was open.
        if let debt, let shown, case let now = Fields(debt), now != shown {
            if name == shown.name { name = now.name }
            if kind == shown.kind { kind = now.kind }
            if balance == shown.balance { balance = now.balance }
            if apr == shown.apr { apr = now.apr }
            if minimum == shown.minimum { minimum = now.minimum }
            self.shown = now
        }
        guard let balanceValue = amountOrZero(balance), let rateValue = rate, let minimumValue = amountOrZero(minimum) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if let debt {
            let changed = abs(debt.balance - balanceValue) > 0.005 || abs(debt.apr - rateValue) > 0.0001 || abs(debt.minimumPayment - minimumValue) > 0.005
            debt.name = trimmed; debt.kind = kind; debt.balance = balanceValue; debt.apr = rateValue; debt.minimumPayment = minimumValue
            if changed { onFiguresChanged() }
        }
        else {
            guard !recorded else { return }     // a second tap while the sheet closes
            recorded = true
            context.insert(Debt(name: trimmed, kind: kind, balance: balanceValue, apr: rateValue, minimumPayment: minimumValue, customRank: nextRank))
        }
        close()
    }
    private func close() { problem = BudgetEditor.saveProblem(context); if problem == nil { dismiss() } else { recorded = false } }
}

private struct DebtPaymentView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    let debt: Debt; let planLine: BudgetCategory?
    /// What the plan has this debt getting for the rest of this month (minimum, plus extra and rolled-over payments).
    let suggested: Double
    @State private var amount = ""; @State private var date = Date(); @State private var recordExpense = true; @State private var recorded = false; @State private var problem: String?

    /// iCloud can take this record away while the sheet is open; reading it then could crash.
    var body: some View {
        if debt.modelContext == nil || debt.isDeleted { Color.clear.onAppear { dismiss() } } else { form }
    }
    private var form: some View { NavigationStack { Form {
        Section {
            LabeledContent("Balance", value: debt.balance.moneyExact)
            TextField("Payment amount", text: $amount).keyboardType(.decimalPad)
            DatePicker("Date", selection: $date, in: ...Date(), displayedComponents: .date)
            if let planLine, planLine.modelContext != nil, !planLine.isDeleted { Toggle("Also log it under \(planLine.name)", isOn: $recordExpense) }
        } footer: {
            let plan = suggested > 0.005 ? "Your plan has \(suggested.moneyExact) going to this debt for the rest of this month." : "Your plan has nothing more due on this debt this month."
            Text(debt.linkedAccountID != nil ? plan : plan + " Recording a payment lowers the balance; if interest was charged, edit the balance to match your statement.")
        }
        if debt.linkedAccountID != nil {
            Section { Label("The balance follows your bank, so recording this only tells the plan this month’s payment is made. The balance updates the next time you open Net worth after the bank posts it.", systemImage: "building.columns").font(.caption) }
        }
        Section { Button("Record payment") { save() }.bold().frame(maxWidth: .infinity).disabled(Double(moneyInput: amount) == nil) }
    }.numberPadDone().navigationTitle(debt.name).saveProblem($problem)
     .onAppear { let value = suggested > 0.005 ? suggested : min(debt.balance, debt.minimumPayment); amount = value > 0 ? String(format: "%.2f", value) : "" }
     .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } } } }

    private func save() {
        guard debt.modelContext != nil, !debt.isDeleted else { dismiss(); return }
        guard let value = Double(moneyInput: amount) else { return }
        guard !recorded else { return }     // a second tap while the sheet closes
        recorded = true
        // A bank-linked balance comes from the bank; the payment only counts toward this month here.
        if debt.linkedAccountID != nil { debt.countTowardMonth(value, on: date) } else { debt.recordPayment(value, on: date) }
        if recordExpense, let planLine, planLine.modelContext != nil, !planLine.isDeleted { context.insert(Transaction(title: "Payment: \(debt.name)", amount: value, date: date, category: planLine.name, ledgerScope: "personal")) }
        problem = BudgetEditor.saveProblem(context); if problem == nil { dismiss() } else { recorded = false }
    }
}
