import SwiftUI
import SwiftData

/// Keeps what each connected account held on the day tracking starts, and the entry for the part of it the budget can use.
@MainActor enum OpeningBalances {
    /// After a sync: records accounts not seen before, and corrects new ones as purchases from before the start post.
    /// - Parameter synced: connections whose balances and transactions have just been fetched together.
    static func record(_ connections: [BankConnectionDTO], transactions: [ImportedBankTransaction], synced: Set<String>, in context: ModelContext, now: Date = .now) {
        guard !synced.isEmpty else { return }
        removeDuplicates(in: context)
        let settings = FinanceSettings.current(in: context), start = TrackingStart.day(settings.trackingStart, now: now), today = Calendar.books.dayKey(for: now)
        let live = Set(connections.flatMap(\.accounts).map(\.id))
        var known = all(context), changed = false
        for connection in connections where synced.contains(connection.itemId) && connection.balancesStale != true {
            let rows = transactions.filter { $0.itemId == connection.itemId && !$0.pending }
            // A bank connected a moment ago may not have sent its transactions yet, or only the last month's; without them the balance
            // can't be worked back.
            let isNew = ISO8601DateFormatter.service(connection.linkedAt).map { now.timeIntervalSince($0) < 2 * 86_400 } ?? true
            let reaches = OpeningMoney.canWorkBack(to: start, earliest: rows.map(\.date).min(), now: now)
            guard !isNew || today == start || (reaches && !rows.isEmpty) else { continue }
            for account in connection.accounts where account.currency == "USD" {
                guard let current = account.currentBalance else { continue }
                let isDebt = ["credit", "loan"].contains(account.type), followsActivity = ["depository", "credit"].contains(account.type)
                let posted = rows.filter { $0.accountId == account.id }.map { (date: $0.date, amount: $0.amount) }
                let balance = OpeningMoney.balance(now: current, isDebt: isDebt, posted: posted, start: start)
                if let mine = known.first(where: { $0.accountID == account.id }) {
                    if followsActivity, !mine.isEdited, mine.dayKey == start, reaches, now.timeIntervalSince(mine.recordedAt) < OpeningMoney.settling, abs(mine.balance - balance) > 0.005 { mine.balance = balance; changed = true }
                } else if let before = known.first(where: { !live.contains($0.accountID) && $0.institution == connection.institutionName && $0.type == account.type && $0.mask == account.mask && (!account.mask.isEmpty || $0.name == account.name) }) {
                    before.accountID = account.id; changed = true       // the same account, after its bank was connected again
                } else {
                    let worked = followsActivity && reaches
                    let new = OpeningBalance(account: account, institution: connection.institutionName, balance: worked ? balance : current, dayKey: worked ? start : today, now: now)
                    context.insert(new); known.append(new); changed = true
                }
            }
        }
        guard changed else { return }
        if settings.trackingStart.isEmpty { settings.trackingStart = start }
        updateEntry(in: context)
        try? context.save()
    }

    /// The one entry for the counted money, dated the day before tracking starts, so it's carried into the first month like any other
    /// money still here. Only after something changed on this device: while iCloud is still delivering, the balances may be missing.
    /// - Parameter mayRemove: not when it's only that other balances haven't arrived.
    static func updateEntry(in context: ModelContext, mayRemove: Bool = true) {
        let rows = all(context), start = TrackingStart.day(FinanceSettings.current(in: context).trackingStart)
        guard let date = TrackingStart.dayBefore(start) else { return }
        let total = OpeningMoney.total(rows.filter { $0.isCounted && $0.canCount && $0.dayKey == start }.map { ($0.balance, $0.isDebt) })
        let entries = BudgetEditor.all(Transaction.self, context).filter { $0.incomeKind == OpeningMoney.kind }.sorted { $0.id.uuidString < $1.id.uuidString }
        entries.dropFirst().forEach(context.delete)
        if total < 0.005 { if mayRemove { entries.first.map(context.delete) } }
        else if let entry = entries.first { if abs(entry.amount - total) > 0.005 { entry.amount = total } }
        else {
            let entry = Transaction(title: "Starting money", amount: total, date: date, category: "Starting money", isIncome: true, ledgerScope: "personal", incomeKind: OpeningMoney.kind)
            entry.externalID = "opening:\(start)"       // one on every device (`removeSyncDuplicates`)
            context.insert(entry)
        }
    }

    /// Two devices can each record an account before iCloud syncs: keep one, the same one everywhere.
    static func removeDuplicates(in context: ModelContext) {
        let groups = Dictionary(grouping: all(context), by: \.accountID).values.filter { $0.count > 1 }
        guard !groups.isEmpty else { return }
        for group in groups {
            let sorted = group.sorted { ($0.isEdited ? 0 : 1, $0.recordedAt, $0.id.uuidString) < ($1.isEdited ? 0 : 1, $1.recordedAt, $1.id.uuidString) }
            sorted[0].isCounted = group.contains(where: \.isCounted)
            sorted.dropFirst().forEach(context.delete)
        }
        try? context.save()
        updateEntry(in: context); try? context.save()
    }
    /// An account marked Business: its money isn't the household's.
    static func stopCounting(_ accountID: String, in context: ModelContext) {
        let counted = all(context).filter { $0.accountID == accountID && $0.isCounted }
        guard !counted.isEmpty else { return }
        counted.forEach { $0.isCounted = false }
        updateEntry(in: context)
    }
    private static func all(_ context: ModelContext) -> [OpeningBalance] { BudgetEditor.all(OpeningBalance.self, context).filter { !$0.isDeleted } }
}

extension ISO8601DateFormatter {
    /// A moment as the bank service writes it ("2027-01-01T18:04:05.123Z").
    static func service(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

/// On Bank accounts: where tracking starts, and the way to the balances it started with.
struct StartingBalancesCard: View {
    @Query private var openings: [OpeningBalance]
    @Query private var settings: [FinanceSettings]

    var body: some View {
        let start = TrackingStart.day(FinanceSettings.pick(settings)?.trackingStart), day = TrackingStart.date(start) ?? .now
        NavigationLink { StartingBalancesView() } label: {
            HStack(spacing: 13) {
                Image(systemName: "flag.checkered").frame(width: 42, height: 42).background(Color.marginLime.opacity(0.5), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Tracking from \(day.formatted(.dateTime.month(.wide).day().year()))").font(.headline)
                    Text(openings.isEmpty ? "Sync a bank to record its starting balance. Older transactions are left out." : openings.contains(where: \.isCounted) ? "See what each account started with. Older transactions are left out." : "Starting balances are in. Choose the money \(day.formatted(.dateTime.month(.wide))) can use.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.marginCard()
        }.buttonStyle(.plain).accessibilityIdentifier("startingBalances")
    }
}

struct StartingBalancesView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \OpeningBalance.name) private var openings: [OpeningBalance]
    @Query private var settings: [FinanceSettings]
    @Query private var debts: [Debt]
    @ObservedObject private var bank = BankSyncViewModel.shared
    @AppStorage("margin.bankAccountScopes") private var accountScopesJSON = "{}"
    @State private var editing: OpeningBalance?
    @State private var typed = ""
    @State private var problem: String?

    private var start: String { TrackingStart.day(FinanceSettings.pick(settings)?.trackingStart) }
    private func name(_ day: String) -> String { TrackingStart.date(day)?.formatted(.dateTime.month(.wide).day()) ?? day }
    private func isPersonal(_ row: OpeningBalance) -> Bool { BankAccountsView.scope(of: row.accountID, mask: row.mask, in: accountScopesJSON) == "personal" }

    var body: some View {
        let start = start, month = TrackingStart.date(start)?.formatted(.dateTime.month(.wide)) ?? ""
        let accounts = Dictionary(bank.connections.flatMap(\.accounts).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        List {
            if openings.isEmpty {
                Section { Text("Open Bank accounts and tap Sync transactions. Each account’s balance as of \(name(start)) is then recorded here. For a bank you just connected, that can take a day or two, until its history arrives.").foregroundStyle(.secondary) }
            } else {
                Section {
                    LabeledContent("Ready for \(month)", value: OpeningMoney.total(openings.filter { $0.isCounted && $0.canCount && $0.dayKey == start }.map { ($0.balance, $0.isDebt) }).moneyExact)
                        .font(.headline).accessibilityIdentifier("startingMoney")
                } footer: { Text("Turn on the accounts you pay personal bills from, such as checking. Leave savings off. Turn on a credit card only if you pay it in full each month, and not if it’s in your debt payoff plan.") }
                let own = openings.filter { !$0.isDebt }, owe = openings.filter(\.isDebt)
                if !own.isEmpty { Section("Own") { ForEach(own) { row($0, now: accounts[$0.accountID]?.currentBalance, start) } } }
                if !owe.isEmpty { Section("Owe") { ForEach(owe) { row($0, now: accounts[$0.accountID]?.currentBalance, start) } } }
            }
        }
        .navigationTitle("Starting balances").saveProblem($problem)
        .alert("Starting balance", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } }), presenting: editing) { row in
            TextField("Balance", text: $typed).keyboardType(.numbersAndPunctuation)
            Button("Save") { if let value = planningNumber(typed, signed: true) { row.balance = value; row.isEdited = true; save() } }
            Button("Cancel", role: .cancel) {}
        } message: { row in Text("What \(row.name) \(row.isDebt ? "owed" : "held") as \(name(row.dayKey)) began, from your bank statement.") }
    }

    @ViewBuilder private func row(_ row: OpeningBalance, now: Double?, _ start: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { typed = String(format: "%.2f", row.balance); editing = row } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name).bold()
                        Text("\(row.institution)\(row.mask.isEmpty ? "" : " •••• \(row.mask)")").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(row.balance.moneyExact).bold()
                        Text("on \(name(row.dayKey))").font(.caption).foregroundStyle(.secondary)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Corrects the starting balance")
            if let now { LabeledContent("Now", value: now.moneyExact).font(.caption).foregroundStyle(.secondary) }
            if !row.isCounted, debts.contains(where: { $0.linkedAccountID == row.accountID }) {
                Text("In your debt payoff plan, which already covers it.").font(.caption).foregroundStyle(.secondary)
            } else if row.canCount, row.dayKey == start, isPersonal(row) || row.isCounted {
                Toggle(row.isDebt ? "Take off what I owed" : "Use for my budget", isOn: Binding(get: { row.isCounted }, set: { row.isCounted = $0; save() })).font(.subheadline).accessibilityIdentifier("count \(row.name)")
            } else if row.canCount, row.dayKey != start {
                Text("Connected after \(name(start)), so it can’t be counted as starting money.").font(.caption).foregroundStyle(.secondary)
            } else if row.canCount { Text("Business account. It isn’t part of your personal budget.").font(.caption).foregroundStyle(.secondary) }
        }.padding(.vertical, 2)
    }
    private func save() { OpeningBalances.updateEntry(in: context); problem = BudgetEditor.saveProblem(context) }
}
