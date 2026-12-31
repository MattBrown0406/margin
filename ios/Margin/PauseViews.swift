import SwiftUI
import SwiftData

/// Today's way in to the 24-hour pause: what's ready to decide, or how many are waiting.
struct PauseCard: View {
    @Query private var items: [PauseItem]
    var body: some View {
        let waiting = items.filter { $0.status == PausePolicy.Status.waiting.rawValue }
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            let ready = waiting.filter { PausePolicy.isReady($0.addedAt, now: timeline.date) }.count
            NavigationLink { PauseListView() } label: {
                HStack(spacing: 13) {
                    Image(systemName: "pause.circle.fill").frame(width: 42, height: 42).background(Color.marginLime.opacity(0.5), in: RoundedRectangle(cornerRadius: 13))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("24-hour pause").font(.headline)
                        Text(ready > 0 ? "\(ready) ready to decide" : waiting.isEmpty ? "Park something you want and sleep on it" : "\(waiting.count) waiting").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }.marginCard()
            }.buttonStyle(.plain).accessibilityIdentifier("pauseCard")
        }
    }
}

struct PauseListView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \PauseItem.addedAt, order: .reverse) private var items: [PauseItem]
    @Query(sort: \Transaction.date, order: .reverse) private var transactions: [Transaction]
    @Query private var categories: [BudgetCategory]
    @State private var adding = false
    @State private var editing: PauseItem?
    @State private var deciding: PauseItem?
    @State private var buying: PauseItem?
    @State private var error: String?

    private func with(_ status: PausePolicy.Status) -> [PauseItem] { items.filter { $0.status == status.rawValue } }

    var body: some View {
        let kept = PausePolicy.kept(items.map { ($0.status, $0.amount, $0.decidedAt) })
        let waiting = with(.waiting).sorted { $0.addedAt < $1.addedAt }, wanted = with(.wanted)
        let past = items.filter { [.letGo, .bought].contains(PausePolicy.Status(rawValue: $0.status)) }.sorted { ($0.decidedAt ?? $0.addedAt) > ($1.decidedAt ?? $1.addedAt) }
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("MONEY KEPT").font(.caption.bold()).foregroundStyle(.secondary)
                    Text(kept.amount.money).font(.system(.largeTitle, design: .rounded).bold())
                    Text(kept.count == 0 ? "When you let something go, it adds up here." : "From \(kept.count) thing\(kept.count == 1 ? "" : "s") you decided you didn’t need.").font(.subheadline).foregroundStyle(.secondary)
                }.padding(.vertical, 4).accessibilityElement(children: .combine).accessibilityIdentifier("moneyKept")
                Button { adding = true } label: { Label("Park something", systemImage: "plus.circle.fill") }.accessibilityIdentifier("parkSomething")
            } footer: { Text("Want something that isn’t in the plan? Park it for 24 hours, then decide. Nothing here counts as spent.") }
            if !waiting.isEmpty {
                Section("Paused") {
                    TimelineView(.periodic(from: .now, by: 30)) { timeline in
                        VStack(alignment: .leading, spacing: 16) { ForEach(waiting) { item in waitingRow(item, now: timeline.date); if item.id != waiting.last?.id { Divider() } } }
                    }
                }
            }
            if !wanted.isEmpty {
                Section { ForEach(wanted) { item in decided(item) { HStack { Button("Bought it") { buying = item }.buttonStyle(.bordered); Button("Let it go") { settle(item, .letGo) }.buttonStyle(.bordered) } } }.onDelete { delete($0, from: wanted) } }
                    header: { Text("Still want") } footer: { Text("Kept for later, with no reminder.") }
            }
            if !past.isEmpty {
                Section("Decided") { ForEach(past.prefix(30)) { item in decided(item) { EmptyView() } }.onDelete { delete($0, from: Array(past.prefix(30))) } }
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("24-hour pause")
        .sheet(isPresented: $adding) { PauseEditView(item: nil) }
        .sheet(item: $editing) { PauseEditView(item: $0) }
        .sheet(item: $buying) { item in
            // Read once by the form; the purchase can still be recorded if iCloud takes the paused item away.
            AddEntryView(transactions: transactions, prefill: isGone(item) ? .init(title: "", amount: 0, category: nil) : .init(title: item.title, amount: item.amount, category: item.category)) { settle(item, .bought) }
        }
        .confirmationDialog("Still want \(deciding.flatMap { isGone($0) ? nil : $0.title } ?? "it")?", isPresented: Binding(get: { deciding != nil }, set: { if !$0 { deciding = nil } }), titleVisibility: .visible) {
            if let item = deciding {
                Button("Record it as an expense") { if !isGone(item) { buying = item } }
                Button("Keep it on the list") { settle(item, .wanted) }
                Button("Give it another day") { if !isGone(item) { item.addedAt = .now; save() } }
            }
        } message: { Text("Whatever you decide is fine.") }
    }

    @ViewBuilder private func waitingRow(_ item: PauseItem, now: Date) -> some View {
        let ready = PausePolicy.isReady(item.addedAt, now: now)
        VStack(alignment: .leading, spacing: 8) {
            Button { editing = item } label: {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.headline)
                        if let category = item.category { Text(category).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(); Text(item.amount.moneyExact).bold()
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Edits this paused item")
            Label(PausePolicy.timeLeft(item.addedAt, now: now), systemImage: ready ? "checkmark.circle.fill" : "clock").font(.subheadline).foregroundStyle(ready ? Color.green : .secondary)
            ViewThatFits(in: .horizontal) { HStack { choices(item, ready: ready) }; VStack(alignment: .leading) { choices(item, ready: ready) } }
        }
    }
    /// Letting go never has to wait; wanting it does.
    @ViewBuilder private func choices(_ item: PauseItem, ready: Bool) -> some View {
        if ready { Button("Still want it") { deciding = item }.buttonStyle(.borderedProminent).tint(.marginInk).accessibilityLabel("Still want \(item.title)") }
        Button("Let it go") { settle(item, .letGo) }.buttonStyle(.bordered).tint(.marginInk).accessibilityLabel("Let \(item.title) go")
    }
    private func decided<Actions: View>(_ item: PauseItem, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                    Text(item.status == PausePolicy.Status.letGo.rawValue ? "Let go" : item.status == PausePolicy.Status.bought.rawValue ? "Bought" : item.category ?? "Whenever you’re ready").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(); Text(item.amount.moneyExact)
            }
            actions()
        }
    }

    /// iCloud can take an item away while a question about it is on screen.
    private func isGone(_ item: PauseItem) -> Bool { item.modelContext == nil || item.isDeleted }
    private func settle(_ item: PauseItem, _ status: PausePolicy.Status) {
        guard !isGone(item) else { return }
        item.status = status.rawValue; item.decidedAt = .now; save()
    }
    private func delete(_ offsets: IndexSet, from list: [PauseItem]) { offsets.map { list[$0] }.forEach(context.delete); save() }
    private func save() {
        do { try BudgetEditor.save(context); error = nil } catch { self.error = "That wasn’t saved. \(BudgetEditor.tryAgain)" }
        Task { await Reminders.reschedule(context: context) }
    }
}

private struct PauseEditView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    let item: PauseItem?
    @Query private var categories: [BudgetCategory]
    @State private var title = ""; @State private var amount = ""; @State private var category: String?
    @State private var error: String?
    @State private var recorded = false
    /// What the item had when the sheet opened.
    @State private var shown: (title: String, amount: String, category: String?)?

    private var name: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !name.isEmpty && Double(moneyInput: amount) != nil }

    var body: some View {
        if let item, item.modelContext == nil || item.isDeleted { Color.clear.onAppear { dismiss() } } else { form }
    }
    private var form: some View { NavigationStack { Form {
        Section {
            TextField("What do you want?", text: $title).accessibilityIdentifier("pauseTitle")
            LabeledContent("Amount") { TextField("0", text: $amount).keyboardType(.decimalPad).multilineTextAlignment(.trailing).accessibilityLabel("Amount").accessibilityIdentifier("pauseAmount") }
            Picker("Category", selection: $category) {
                Text("Not sure yet").tag(String?.none)
                ForEach(categories.inPlanOrder) { Text($0.name).tag(Optional($0.name)) }
                if let category, !categories.contains(where: { $0.name == category }) { Text(category).tag(Optional(category)) }
            }
        } footer: { Text(item == nil ? "Stabilis lets you know when the 24 hours are up, if notifications are allowed." : "Changing this doesn’t restart the 24 hours.") }
        if let error { Text(error).foregroundStyle(.red) }
        if let item { Section { Button("Remove from the list", role: .destructive) { context.delete(item); save() } } }
    }.numberPadDone().navigationTitle(item == nil ? "Park something" : "Edit").navigationBarTitleDisplayMode(.inline)
     .onAppear { if let item, shown == nil { title = item.title; amount = String(format: "%.2f", item.amount); category = item.category; shown = (title, amount, category) } }
     .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
            Button(item == nil ? "Park it" : "Save") {
                takeNewer()
                guard let value = Double(moneyInput: amount) else { return }
                if let item { item.title = name; item.amount = value; item.category = category } else {
                    guard !recorded else { return }     // a second tap while the sheet closes
                    recorded = true; context.insert(PauseItem(title: name, amount: value, category: category))
                }
                save()
            }.disabled(!canSave)
        }
     } } }

    /// What the person left alone takes what the item has now: another device may have changed it while this was open.
    private func takeNewer() {
        guard let item, item.modelContext != nil, !item.isDeleted, let shown else { return }
        let now = (title: item.title, amount: String(format: "%.2f", item.amount), category: item.category)
        if title == shown.title { title = now.title }
        if amount == shown.amount { amount = now.amount }
        if category == shown.category { category = now.category }
        self.shown = now
    }
    private func save() {
        do { try BudgetEditor.save(context) } catch { self.error = "That wasn’t saved. \(BudgetEditor.tryAgain)"; recorded = false; return }
        let context = context, isNew = item == nil
        Task { @MainActor in
            // Asked for the first time something is parked; declining only means no reminder.
            if isNew { _ = await Reminders.requestPermission() }
            await Reminders.reschedule(context: context)
        }
        dismiss()
    }
}
