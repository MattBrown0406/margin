import SwiftUI
import SwiftData

private let lineIcons = ["house.fill", "bolt.fill", "drop.fill", "wifi", "phone.fill", "cart.fill", "fork.knife", "cup.and.saucer.fill", "fuelpump.fill", "car.fill", "wrench.fill", "bus.fill",
                         "airplane", "heart", "cross.case.fill", "figure.run", "book.fill", "graduationcap.fill", "gift.fill", "pawprint.fill", "tshirt.fill", "person.fill", "sparkles", "tv.fill",
                         "gamecontroller.fill", "leaf.fill", "shield.fill", "banknote.fill", "creditcard.fill", "percent", "star.fill", "circle"]

/// A grid of icons to choose from.
private struct IconPicker: View {
    @Binding var icon: String
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 8)], spacing: 8) {
            ForEach(lineIcons.contains(icon) ? lineIcons : [icon] + lineIcons, id: \.self) { name in
                Button { icon = name } label: {
                    Image(systemName: name).frame(width: 44, height: 44)
                        .background(icon == name ? Color.marginLime : Color.black.opacity(0.05), in: RoundedRectangle(cornerRadius: 11))
                }.buttonStyle(.plain).accessibilityLabel(name.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(of: ".", with: " "))
                    .accessibilityAddTraits(icon == name ? .isSelected : [])
            }
        }.padding(.vertical, 4)
    }
}

// MARK: - The whole budget

/// Plan › Budget › Edit budget: every line by group, to add, open, reorder and regroup.
struct BudgetEditorView: View {
    @Environment(\.modelContext) private var context
    @Query private var categories: [BudgetCategory]
    @State private var editing: BudgetCategory?
    @State private var adding = false
    /// Kept after the alert closes: SwiftUI may close it before running its button.
    @State private var renamingGroup: String?; @State private var isRenamingGroup = false
    @State private var groupName = ""
    @State private var error: String?

    var body: some View {
        let places = categories.map(\.place), groups = PlanOrder.groups(places), byID = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        List {
            Section {
                LabeledContent("Planned each month", value: categories.reduce(0) { $0 + $1.monthlyLimit }.money).bold()
                Button { adding = true } label: { Label("Add a line", systemImage: "plus.circle.fill") }.accessibilityIdentifier("addLine")
            } footer: { Text("Tap a line to rename it, change its amount or group, or delete it. Tap Edit, or touch and hold, to drag lines into the order you like.") }
            ForEach(Array(groups.enumerated()), id: \.element.name) { index, group in
                Section {
                    ForEach(group.lines, id: \.id) { place in if let line = byID[place.id] { row(line) } }
                        .onMove { source, destination in reorder(PlanOrder.moving(in: group.name, from: source, to: destination, lines: places)) }
                } header: {
                    HStack {
                        Text(group.name); Spacer()
                        Menu {
                            Button("Move group up", systemImage: "arrow.up") { reorder(PlanOrder.moving(group: group.name, by: -1, in: places)) }.disabled(index == 0)
                            Button("Move group down", systemImage: "arrow.down") { reorder(PlanOrder.moving(group: group.name, by: 1, in: places)) }.disabled(index == groups.count - 1)
                            Button("Rename group", systemImage: "pencil") { groupName = group.name; renamingGroup = group.name; isRenamingGroup = true }
                        } label: { Image(systemName: "ellipsis.circle").padding(.vertical, 4) }.textCase(nil).accessibilityLabel("\(group.name) group options")
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("Edit budget").toolbar { EditButton() }
        .sheet(item: $editing) { LineEditView(line: $0) }
        .sheet(isPresented: $adding) { LineEditView(line: nil) }
        .alert("Rename group", isPresented: $isRenamingGroup) {
            TextField("Group name", text: $groupName)
            Button("Rename") { renameGroup() }.disabled(BudgetNames.clean(groupName).isEmpty || BudgetNames.clean(groupName).count > BudgetNames.maxLength)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Using another group’s name joins the two.") }
    }

    private func row(_ line: BudgetCategory) -> some View {
        Button { editing = line } label: {
            HStack {
                Label { VStack(alignment: .leading, spacing: 2) { Text(line.name); if let detail = detail(line) { Text(detail).font(.caption).foregroundStyle(.secondary) } } }
                    icon: { Image(systemName: line.icon).foregroundStyle(Color.marginInk) }
                Spacer(); Text(line.monthlyLimit.money).bold()
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("line-\(line.name)").accessibilityHint("Opens this line to edit")
    }
    private func detail(_ line: BudgetCategory) -> String? {
        let parts = [line.kind == .fund ? "Fund" : line.kind == .everyday ? "Everyday" : nil, line.dueDay.map { "Due the \($0.ordinal)" }, line.canWait ? "Can wait" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    private func reorder(_ numbers: [UUID: Int]) { BudgetEditor.apply(numbers, to: categories); save() }
    private func save() { do { try BudgetEditor.save(context); error = nil } catch { self.error = "That change wasn’t saved. \(BudgetEditor.tryAgain)" } }
    private func renameGroup() {
        guard let old = renamingGroup else { return }
        let new = BudgetNames.clean(groupName)
        guard !new.isEmpty, new.count <= BudgetNames.maxLength else { return }
        // Joining another group: its lines go last there, in their order.
        let moving = categories.inPlanOrder.filter { $0.groupName == old }, joins = categories.contains { $0.groupName == new }
        for line in moving {
            line.groupName = new
            if joins, old != new { BudgetEditor.apply(PlanOrder.placingLast(line.id, in: categories.map(\.place)), to: categories) }
        }
        save()
    }
}

// MARK: - One line

/// Adds a budget line, or changes everything about one.
struct LineEditView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    let line: BudgetCategory?
    @Query private var categories: [BudgetCategory]
    @Query private var goals: [SavingsGoal]
    @Query private var transactions: [Transaction]
    @Query private var settingsList: [FinanceSettings]
    @State private var name = ""; @State private var icon = "circle"; @State private var group = ""; @State private var newGroup = ""
    @State private var amount = ""; @State private var kind = LineKind.everyday
    @State private var hasDueDay = false; @State private var dueDay = 1
    @State private var balance = ""; @State private var target = ""; @State private var hasTargetDate = false; @State private var targetDate = Date.now
    @State private var canWait = false
    @State private var loaded = false
    /// What the form showed when it opened.
    @State private var shown: Fields?
    private struct Fields {
        let name: String, icon: String, group: String, amount: String, kind: LineKind, hasDueDay: Bool, dueDay: Int, canWait: Bool
        let balance: String, target: String, hasTargetDate: Bool, targetDate: Date
        init(_ line: BudgetCategory) {
            name = line.name; icon = line.icon; group = line.groupName; amount = String(format: "%.2f", line.monthlyLimit); kind = line.kind
            hasDueDay = line.dueDay != nil; dueDay = min(31, max(1, line.dueDay ?? 1)); canWait = line.canWait
            balance = String(format: "%.2f", line.fundBalance); target = String(format: "%.2f", line.fundTarget)
            hasTargetDate = line.fundTargetDate != nil; targetDate = line.fundTargetDate ?? .now
        }
    }
    @State private var error: String?

    private static let newGroupTag = "\u{1}new"
    private var taxLineName: String { FinanceSettings.pick(settingsList)?.taxLineName ?? "Tax reserve" }
    private var isTaxLine: Bool { line.map { $0.name.caseInsensitiveCompare(taxLineName) == .orderedSame } ?? false }
    private var groupNames: [String] { PlanOrder.groups(categories.map(\.place)).map(\.name) }
    private var others: [String] { categories.filter { $0.id != line?.id }.map(\.name) }
    private func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
    /// The goal that is this fund's own pot, and one that merely has the name being typed.
    private var pairedGoal: SavingsGoal? { line.flatMap { line in line.isFund ? goals.first { same($0.name, line.name) } : nil } }
    private var nameProblem: String? {
        if let problem = BudgetNames.problem(name, others: others) { return problem.message }
        // A line on another goal's name would fold two pots into one, or leave two things under one name. (A new fund may join a goal.)
        if line.map({ !same($0.name, BudgetNames.clean(name)) }) ?? (kind != .fund), goals.contains(where: { $0.id != pairedGoal?.id && same($0.name, BudgetNames.clean(name)) }) {
            return "You have a goal called “\(BudgetNames.clean(name))”. Choose another name, so the two balances don’t mix."
        }
        return nil
    }
    private var chosenGroup: String { BudgetNames.clean(group == Self.newGroupTag ? newGroup : group) }
    private var canSave: Bool {
        nameProblem == nil && !chosenGroup.isEmpty && chosenGroup.count <= BudgetNames.maxLength && planningNumber(amount) != nil
            && (kind != .fund || (planningNumber(balance.isEmpty ? "0" : balance) != nil && planningNumber(target.isEmpty ? "0" : target) != nil))
    }
    @State private var leftToAssign = 0.0; @State private var movedFromNet: Bool?; @State private var unshown = 0.0
    /// The goal a new fund of this name would be one pot with.
    private var joining: SavingsGoal? { kind == .fund && line?.isFund != true ? goals.first { same($0.name, BudgetNames.clean(name)) } : nil }
    /// How much more the fund holds than it did, beyond what earlier months' plan or a refund put there (`unshown`).
    private var raise: Double { kind == .fund ? (planningNumber(balance) ?? 0) - (line?.isFund == true ? (line?.fundBalance ?? 0) + unshown : joining?.saved ?? 0) : 0 }
    /// Until the person says: more in a fund they already had was most likely just moved there; what a new one holds was there before.
    private var cameFromNet: Bool { movedFromNet ?? (line?.isFund == true) }
    /// Entries already saved under the name being typed (from a line deleted earlier).
    private var earlierEntries: Int {
        let new = BudgetNames.clean(name)
        guard !new.isEmpty, !same(new, line?.name ?? "") else { return 0 }
        return transactions.filter { !$0.isIncome && $0.ledgerScope == "personal" && $0.splitParts.contains { same($0.category, new) } }.count
    }

    var body: some View {
        if let line, line.modelContext == nil || line.isDeleted { Color.clear.onAppear { dismiss() } } else { form }
    }

    private var form: some View { NavigationStack { Form {
        Section {
            TextField("Name", text: $name).accessibilityIdentifier("lineName")
            field("Planned each month", $amount, id: "lineAmount")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if loaded, !name.isEmpty, let nameProblem { Text(nameProblem).foregroundStyle(Color.marginCoral) }
                if earlierEntries > 0 { Text("\(earlierEntries) earlier \(earlierEntries == 1 ? "entry" : "entries") saved under this name will count in it.") }
                if line != nil { Text("A new name is used everywhere, past entries included. Month-end closes you’ve saved keep the old one.") }
            }
        }
        Section {
            Picker("Type", selection: $kind) { ForEach(LineKind.allCases) { Text($0.title).tag($0) } }.disabled(isTaxLine).accessibilityIdentifier("lineKind")
            if kind == .fixed {
                Toggle("Has a due day", isOn: $hasDueDay)
                if hasDueDay { Picker("Due day", selection: $dueDay) { ForEach(1...31, id: \.self) { Text($0.ordinal).tag($0) } } }
            }
            if kind == .fund {
                field("In it now", $balance, id: "fundBalance")
                if MovedFromNetToggle.applies(raise: raise, left: leftToAssign) { MovedFromNetToggle(raise: raise, left: leftToAssign, isOn: Binding(get: { cameFromNet }, set: { movedFromNet = $0 })) }
                field("Target", $target, id: "fundTarget")
                Toggle("Has a target date", isOn: $hasTargetDate)
                if hasTargetDate { DatePicker("Target date", selection: $targetDate, displayedComponents: .date) }
            }
        } footer: {
            Text(isTaxLine ? "Taxes keeps your tax reserve in this line, so its type can’t change." : kind.detail + (kind == .fund && (pairedGoal ?? joining) != nil ? " It shares its balance and target with your goal of the same name." : "")
                 + (joining.map { $0.saved > 0.005 ? " That goal holds \($0.saved.moneyExact); leave the balance empty to keep it." : "" } ?? ""))
        }
        Section("Group") {
            Picker("Group", selection: $group) {
                ForEach(groupNames, id: \.self) { Text($0).tag($0) }
                Text("New group…").tag(Self.newGroupTag)
            }
            if group == Self.newGroupTag { TextField("New group’s name", text: $newGroup).accessibilityIdentifier("newGroup") }
        }
        if !isTaxLine {
            Section { Toggle("Can wait in a lean month", isOn: $canWait) } footer: { Text("If pay is slow, the lean-month plan suggests trimming this line. Nothing changes until you say so.") }
        }
        Section("Icon") { IconPicker(icon: $icon) }
        if let error { Section { Text(error).foregroundStyle(.red) } }
        if let line {
            Section {
                if let problem = BudgetEditor.deletionProblem(line, lines: categories, taxLineName: taxLineName) { Text(problem).font(.subheadline).foregroundStyle(.secondary) }
                else { NavigationLink("Delete this line") { DeleteLineView(line: line) { dismiss() } }.foregroundStyle(Color.marginCoral).accessibilityIdentifier("deleteLine") }
            }
        }
    }.numberPadDone().navigationTitle(line == nil ? "Add a line" : "Edit line").navigationBarTitleDisplayMode(.inline).onAppear(perform: load)
     .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(!canSave) }
     } } }

    private func field(_ title: String, _ text: Binding<String>, id: String) -> some View {
        LabeledContent(title) { TextField("0", text: text).keyboardType(.decimalPad).multilineTextAlignment(.trailing).accessibilityLabel(title).accessibilityIdentifier(id) }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true; leftToAssign = NetAssignment.leftToAssign(in: context)
        if let line, line.isFund { unshown = NetAssignment.unshown(line.name, in: context) }
        guard let line else { group = groupNames.first ?? Self.newGroupTag; if groupNames.isEmpty { newGroup = "Everyday" }; return }
        let now = Fields(line); shown = now
        name = now.name; icon = now.icon; group = now.group; amount = now.amount; kind = now.kind; hasDueDay = now.hasDueDay; dueDay = now.dueDay; canWait = now.canWait
        balance = now.balance; target = now.target; hasTargetDate = now.hasTargetDate; targetDate = now.targetDate
    }
    /// Fields the person left alone take what the line has now: another device may have changed them while this was open.
    private func takeNewer(from line: BudgetCategory) {
        guard let shown else { return }
        let now = Fields(line)
        func take<T: Equatable>(_ field: Binding<T>, _ key: KeyPath<Fields, T>) { if field.wrappedValue == shown[keyPath: key] { field.wrappedValue = now[keyPath: key] } }
        take($name, \.name); take($icon, \.icon); take($group, \.group); take($amount, \.amount); take($kind, \.kind); take($hasDueDay, \.hasDueDay); take($dueDay, \.dueDay)
        take($canWait, \.canWait); take($balance, \.balance); take($target, \.target); take($hasTargetDate, \.hasTargetDate); take($targetDate, \.targetDate)
        self.shown = now
    }

    private func save() {
        // Someone else's edit (another device) may have taken the line away while this was open.
        if let line, line.modelContext == nil || line.isDeleted { dismiss(); return }
        if let line { takeNewer(from: line) }
        guard canSave, let planned = planningNumber(amount) else { return }
        let new = BudgetNames.clean(name), before = line?.kind, moved = cameFromNet && raise > 0.005 ? raise : 0, left = moved > 0 ? NetAssignment.leftToAssign(in: context) : 0, held = line?.isFund == true ? line?.fundBalance : nil
        var made: BudgetCategory! = line
        BudgetEditor.edit(in: context) {
            if let line {
                BudgetEditor.rename(line, to: new, in: context)
                if abs(line.monthlyLimit - planned) > 0.004 || line.kind != kind || line.dueDay != (kind == .fixed && hasDueDay ? dueDay : nil) { BudgetEditor.keepPast(of: line) }
                if abs(line.monthlyLimit - planned) > 0.004 { line.monthlyLimit = planned; line.leanOriginalLimit = nil; line.leanTrimmedLimit = nil; line.leanUntilMonthKey = "" }
            } else {
                made = BudgetCategory(name: new, icon: icon, monthlyLimit: planned, colorHex: "2A9D8F", groupName: chosenGroup)
                made.addedByHand = true
                context.insert(made); BudgetEditor.takeName(new, in: context)
            }
            let saved: BudgetCategory = made
            saved.icon = icon
            saved.isFund = kind == .fund; saved.isFlexible = kind == .everyday
            saved.dueDay = kind == .fixed && hasDueDay ? dueDay : nil
            if line == nil { BudgetEditor.startPlan(of: saved, in: context) }
            let wasWaiting = saved.canWait
            saved.canWait = canWait && !isTaxLine
            if saved.canWait, !wasWaiting { saved.waitOrder = (categories.filter { $0.canWait && $0.id != saved.id }.map(\.waitOrder).max() ?? 0) + 1 }
            if kind == .fund {
                saved.fundBalance = planningNumber(balance.isEmpty ? "0" : balance) ?? 0; saved.fundTarget = planningNumber(target.isEmpty ? "0" : target) ?? 0
                saved.fundTargetDate = hasTargetDate ? targetDate : nil
                // A fund and a goal with the same name are one pot of money. A goal that already holds something wins over a
                // fund only now taking its name; otherwise the figures just typed do.
                if let goal = goals.first(where: { same($0.name, new) }) {
                    if before != .fund, saved.fundBalance == 0 { saved.fundBalance = goal.saved } else { goal.saved = saved.fundBalance }
                    if saved.fundTarget == 0 { saved.fundTarget = goal.target } else { goal.target = saved.fundTarget }
                }
            }
            if let before { BudgetEditor.kindChanged(saved, from: before, in: context) }
            if kind == .fund {
                let recorded = moved > 0 ? BudgetEditor.recordMoved(moved, to: new, left: left, in: context) : 0
                BudgetEditor.balanceTyped(saved, was: held, moved: recorded, in: context)
            }
        }
        let saved: BudgetCategory = made
        let lines = categories.contains { $0.id == saved.id } ? categories : categories + [saved]
        if line == nil || saved.groupName != chosenGroup {
            saved.groupName = chosenGroup
            BudgetEditor.apply(PlanOrder.placingLast(saved.id, in: lines.map(\.place)), to: lines)
        }
        do { try BudgetEditor.save(context); dismiss() } catch { self.error = "That wasn’t saved. \(BudgetEditor.tryAgain)" }
    }
}

/// What happens to a line's entries when it goes, chosen before anything is deleted.
private struct DeleteLineView: View {
    @Environment(\.modelContext) private var context
    let line: BudgetCategory
    let done: () -> Void
    @Query private var categories: [BudgetCategory]
    @Query private var goals: [SavingsGoal]
    @Query private var transactions: [Transaction]
    @State private var destination: UUID?
    @State private var confirming = false
    @State private var error: String?

    var body: some View {
        // Deleting the line closes this screen a moment later; don't read the line in between.
        if line.modelContext == nil || line.isDeleted { Color.clear } else { form }
    }

    private var form: some View {
        let name = line.name, count = transactions.filter { BudgetEditor.usesLine($0, name) }.count
        let target = destination.flatMap { id in categories.first { $0.id == id } }
        let goalKeepsIt = goals.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return Form {
            Section {
                Text(count == 0 ? "Nothing is recorded under \(name)." : "\(count) \(count == 1 ? "entry is" : "entries are") recorded under \(name). You can move \(count == 1 ? "it" : "them") to another line or leave \(count == 1 ? "it" : "them") as \(count == 1 ? "it is" : "they are").")
                if count > 0 || (line.isFund && line.fundBalance > 0.005 && !goalKeepsIt) {
                    Picker("Move to", selection: $destination) {
                        Text("Leave as “\(name)”").tag(UUID?.none)
                        ForEach(categories.inPlanOrder.filter { $0.id != line.id }) { Text($0.name).tag(Optional($0.id)) }
                    }.accessibilityIdentifier("moveTo")
                }
            } footer: {
                if count > 0 {
                    Text(target.map { "They’ll count in \($0.name), this month’s included. Merchants you usually file under \(name) will be filed there too." }
                         ?? "They stay in Activity and Reports under \(name), but no longer count against a line in your plan.")
                }
            }
            if line.isFund, line.fundBalance > 0.005 {
                Section { Text(goalKeepsIt ? "Your \(name) goal keeps the \(line.fundBalance.moneyExact) saved in this fund."
                               : target?.isFund == true ? "Its balance of \(line.fundBalance.moneyExact) moves to \(target?.name ?? "")."
                               : "What you saved in it from your Net goes back to “to assign”. The rest of its \(line.fundBalance.moneyExact) won’t be tracked any more, unless you move it to another fund. No real money moves.").font(.subheadline) }
            }
            Section {
                Button("Delete \(name)", role: .destructive) { confirming = true }.accessibilityIdentifier("confirmDelete")
            } footer: { Text("This takes \(line.monthlyLimit.money) a month out of your plan. Net already assigned to it this month \(target == nil ? "goes back to “to assign”" : "moves too, or goes back to “to assign”").") }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("Delete \(name)").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete \(name)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Delete \(name)", role: .destructive) {
                BudgetEditor.delete(line, movingTo: target, in: context)
                do { try BudgetEditor.save(context); done() } catch { self.error = BudgetEditor.tryAgain }
            }
        } message: { Text(target.map { "Its entries move to \($0.name)." } ?? "Its entries keep the name \(name).") }
    }
}

// MARK: - Goals

struct GoalsView: View {
    @Query private var goals: [SavingsGoal]
    @State private var editing: SavingsGoal?
    @State private var adding = false
    var body: some View { ScrollView { VStack(alignment: .leading, spacing: 18) {
        Text("Goals").font(.largeTitle.bold()); Text("Savings is a promise to your future self.").foregroundStyle(.secondary)
        ForEach(goals.oldestFirst) { goal in VStack(alignment: .leading, spacing: 14) {
            Image(systemName: goal.icon).font(.title).foregroundStyle(Color.marginInk).accessibilityHidden(true); Text(goal.name).font(.title2.bold())
            Text("\(goal.saved.money) saved of \(goal.target.money)")
            ProgressView(value: goal.target > 0 ? min(max(0, goal.saved/goal.target), 1) : 1).tint(.marginLime).scaleEffect(y: 2)
            Text("\((goal.target > 0 ? goal.saved / goal.target : 1).wholePercent) complete · by \(goal.targetDate.formatted(.dateTime.month(.wide).year()))").font(.caption.bold()).foregroundStyle(.secondary)
            Button("Update or edit") { editing = goal }.buttonStyle(.bordered).tint(.marginInk).accessibilityLabel("Update or edit \(goal.name)") }.frame(maxWidth: .infinity, alignment: .leading).marginCard() }
        Button { adding = true } label: { Label("Add a goal", systemImage: "plus.circle.fill").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).tint(.marginInk).accessibilityIdentifier("addGoal")
    }.padding() }.background(Color.marginCream.ignoresSafeArea()).navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { GoalEditView(goal: $0) }.sheet(isPresented: $adding) { GoalEditView(goal: nil) } }
}

/// Adds a goal, records money moved into one, or changes or deletes it.
struct GoalEditView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    @Query private var categories: [BudgetCategory]
    @Query private var goals: [SavingsGoal]
    let goal: SavingsGoal?
    @State private var name = ""; @State private var icon = "star.fill"; @State private var date = Calendar.books.date(byAdding: .year, value: 1, to: .now) ?? .now
    @State private var added = ""; @State private var saved = ""; @State private var target = ""
    @State private var loaded = false; @State private var confirmDelete = false; @State private var error: String?
    /// What the form showed when it opened.
    @State private var shown: Fields?
    private struct Fields {
        let name: String, icon: String, date: Date, saved: String, target: String
        init(_ goal: SavingsGoal) { name = goal.name; icon = goal.icon; date = goal.targetDate; saved = String(format: "%.2f", goal.saved); target = String(format: "%.2f", goal.target) }
    }

    private func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
    /// Blank or "0" means zero; anything else must be a valid amount.
    private func amountOrZero(_ text: String) -> Double? { text.trimmingCharacters(in: .whitespaces).isEmpty ? 0 : planningNumber(text) }
    @State private var leftToAssign = 0.0; @State private var movedFromNet: Bool?; @State private var unshown = 0.0
    private var raise: Double { (amountOrZero(added) ?? 0) + (amountOrZero(saved) ?? 0) - (goal?.saved ?? joining?.fundBalance ?? 0) - unshown }
    /// The fund a new goal of this name would share its balance with.
    private var joining: BudgetCategory? { goal == nil ? categories.first { $0.isFund && same($0.name, BudgetNames.clean(name)) } : nil }
    private var cameFromNet: Bool { movedFromNet ?? (goal != nil) }
    private var fund: BudgetCategory? { goal.flatMap { goal in categories.first { $0.isFund && same($0.name, goal.name) } } }
    private var nameProblem: String? {
        if let problem = BudgetNames.problem(name, others: goals.filter { $0.id != goal?.id }.map(\.name)) { return problem.message }
        let new = BudgetNames.clean(name)
        // A goal can't take a line's name, except that a new goal with a fund's name joins that fund.
        if goal.map({ !same($0.name, new) }) ?? true, categories.contains(where: { $0.id != fund?.id && same($0.name, new) && !(goal == nil && $0.isFund) }) { return "You have a budget line called “\(new)”. Choose another name." }
        return nil
    }
    private var canSave: Bool { nameProblem == nil && amountOrZero(added) != nil && amountOrZero(saved) != nil && Double(moneyInput: target) != nil }

    var body: some View {
        if let goal, goal.modelContext == nil || goal.isDeleted { Color.clear.onAppear { dismiss() } } else { form }
    }
    private var form: some View { NavigationStack { Form {
        if let goal {
            Section { TextField("Amount to add", text: $added).keyboardType(.decimalPad).accessibilityIdentifier("goalAdd") } header: { Text("Add money") } footer: { Text("What you just moved into savings for \(goal.name).") }
        }
        Section {
            TextField("Name", text: $name).accessibilityIdentifier("goalName")
            LabeledContent("Saved so far") { TextField("0", text: $saved).keyboardType(.decimalPad).multilineTextAlignment(.trailing).accessibilityLabel("Saved so far").accessibilityIdentifier("goalSaved") }
            if MovedFromNetToggle.applies(raise: raise, left: leftToAssign) { MovedFromNetToggle(raise: raise, left: leftToAssign, isOn: Binding(get: { cameFromNet }, set: { movedFromNet = $0 })) }
            LabeledContent("Target") { TextField("Target", text: $target).keyboardType(.decimalPad).multilineTextAlignment(.trailing).accessibilityLabel("Target").accessibilityIdentifier("goalTarget") }
            DatePicker("Target date", selection: $date, displayedComponents: .date)
        } header: { Text("Goal") } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !name.isEmpty, let nameProblem { Text(nameProblem).foregroundStyle(Color.marginCoral) }
                if fund != nil { Text("Shares its name, balance and target with the fund in your budget.") }
                else if goal == nil, categories.contains(where: { $0.isFund && same($0.name, BudgetNames.clean(name)) }) { Text("This will share its balance and target with the fund of the same name in your budget.") }
            }
        }
        Section("Icon") { IconPicker(icon: $icon) }
        if let error { Section { Text(error).foregroundStyle(.red) } }
        if goal != nil { Section { Button("Delete goal", role: .destructive) { confirmDelete = true }.accessibilityIdentifier("deleteGoal") } }
    }.numberPadDone().navigationTitle(goal == nil ? "Add a goal" : "Edit goal").navigationBarTitleDisplayMode(.inline).onAppear(perform: load)
     .confirmationDialog("Delete \(goal?.name ?? "goal")?", isPresented: $confirmDelete, titleVisibility: .visible) {
        Button("Delete goal", role: .destructive) {
            guard let goal else { return }
            BudgetEditor.delete(goal, in: context)
            do { try BudgetEditor.save(context); dismiss() } catch { self.error = BudgetEditor.tryAgain }
        }
     } message: { Text(fund != nil ? "The fund in your budget stays, with its balance." : "Your savings aren’t affected; Stabilis just stops tracking this goal.") }
     .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(!canSave) }
     } } }

    private func load() {
        guard !loaded else { return }
        loaded = true; leftToAssign = NetAssignment.leftToAssign(in: context)
        guard let goal else { return }
        unshown = NetAssignment.unshown(goal.name, in: context)
        let now = Fields(goal); shown = now
        name = now.name; icon = now.icon; date = now.date; saved = now.saved; target = now.target
    }
    /// Fields the person left alone take what the goal has now: another device may have added to it while this was open.
    private func takeNewer(from goal: SavingsGoal) {
        guard let shown else { return }
        let now = Fields(goal)
        func take<T: Equatable>(_ field: Binding<T>, _ key: KeyPath<Fields, T>) { if field.wrappedValue == shown[keyPath: key] { field.wrappedValue = now[keyPath: key] } }
        take($name, \.name); take($icon, \.icon); take($date, \.date); take($saved, \.saved); take($target, \.target)
        self.shown = now
    }
    private func save() {
        if let goal, goal.modelContext == nil || goal.isDeleted { dismiss(); return }
        if let goal { takeNewer(from: goal) }
        guard canSave, let add = amountOrZero(added), let current = amountOrZero(saved), let goalTarget = Double(moneyInput: target) else { return }
        let moved = cameFromNet && raise > 0.005 ? raise : 0, left = moved > 0 ? NetAssignment.leftToAssign(in: context) : 0
        let new = BudgetNames.clean(name), total = ((current + add) * 100).rounded() / 100, item: SavingsGoal
        if let goal {
            guard goal.modelContext != nil, !goal.isDeleted else { dismiss(); return }
            BudgetEditor.rename(goal, to: new, in: context); item = goal
        } else {
            item = SavingsGoal(name: new, target: goalTarget, targetDate: date); item.addedByHand = true
            context.insert(item); BudgetEditor.forget(.goal, new, in: context)
        }
        item.saved = total; item.target = goalTarget; item.targetDate = date; item.icon = icon
        // Keep the same-named sinking fund (the Peace Number) in step: they are one pot of money.
        let recorded = moved > 0 ? BudgetEditor.recordMoved(moved, to: new, left: left, in: context) : 0
        for fund in categories where fund.isFund && same(fund.name, new) {
            let held = fund.fundBalance
            if goal == nil, total == 0 { item.saved = held } else { fund.fundBalance = item.saved; BudgetEditor.balanceTyped(fund, was: held, moved: recorded, in: context) }
            fund.fundTarget = item.target
        }
        do { try BudgetEditor.save(context); dismiss() } catch { self.error = "That wasn’t saved. \(BudgetEditor.tryAgain)" }
    }
}
