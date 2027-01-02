import SwiftUI
import SwiftData
import Charts

/// Everything owned minus everything owed, with a month-by-month trend. Assets are entered by hand or come from
/// connected bank accounts; debts come from the payoff plan (and connected cards or loans not in it yet).
struct NetWorthView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Asset.createdAt) private var assets: [Asset]
    @Query(sort: \Debt.createdAt) private var debts: [Debt]
    @Query(sort: \NetWorthSnapshot.monthStart) private var snapshots: [NetWorthSnapshot]
    @StateObject private var bank = BankSyncViewModel()
    @State private var editing: Asset?
    @State private var adding = false
    /// Set once the bank balances are known (or there are none to know), so a failed load never writes a snapshot.
    @State private var balancesKnown = false
    /// The load has finished, so balances that aren't known are missing rather than on their way.
    @State private var loaded = false

    private static let assetTypes: Set<String> = ["depository", "investment", "brokerage"]
    private static let debtTypes: Set<String> = ["credit", "loan"]
    private var connectedAccounts: [BankAccountDTO] { bank.connections.flatMap(\.accounts).filter { $0.currency == "USD" } }
    private var connectedAssets: [BankAccountDTO] { connectedAccounts.filter { Self.assetTypes.contains($0.type) } }
    /// Connected cards and loans the payoff plan doesn't already follow.
    private var connectedDebts: [BankAccountDTO] {
        let linked = Set(debts.compactMap(\.linkedAccountID))
        return connectedAccounts.filter { Self.debtTypes.contains($0.type) && !linked.contains($0.id) }
    }
    /// Connected cards and loans that are probably a debt already listed. Not counted, or recorded, until the person says.
    private var lookalikes: [String: String] {
        BankLinks.lookalikes(debts: debts.filter { $0.linkedAccountID == nil }.map { ($0.name, $0.balance) }, accounts: connectedDebts.map { ($0.id, $0.name, $0.currentBalance) })
    }
    private var missingBalances: Bool { !lookalikes.isEmpty || balanceUnavailable }
    private var balanceUnavailable: Bool { (loaded && !balancesKnown) || bank.connections.contains { $0.balancesStale == true } || (connectedAssets + connectedDebts).contains { $0.currentBalance == nil } }
    private var assetsTotal: Double { assets.reduce(0) { $0 + $1.value } + connectedAssets.reduce(0) { $0 + ($1.currentBalance ?? 0) } }
    private var debtsTotal: Double { debts.reduce(0) { $0 + max(0, $1.balance) } + { let same = lookalikes; return connectedDebts.filter { same[$0.id] == nil }.reduce(0) { $0 + max(0, $1.currentBalance ?? 0) } }() }

    var body: some View {
        let assetsTotal = assetsTotal, debtsTotal = debtsTotal, same = lookalikes
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(missingBalances ? "KNOWN NET WORTH" : "NET WORTH").font(.caption.bold()).foregroundStyle(.secondary)
                    Text((assetsTotal - debtsTotal).money).font(.system(size: 40, weight: .bold, design: .rounded)).foregroundStyle(assetsTotal - debtsTotal < 0 ? Color.marginCoral : .primary)
                    if !missingBalances, let change = monthChange { Text("\(change >= 0 ? "Up" : "Down") \(abs(change).money) since \(previousSnapshot?.month.formatted(.dateTime.month(.wide)) ?? "last month")").font(.subheadline).foregroundStyle(change >= 0 ? Color.green : Color.marginCoral) }
                }.padding(.vertical, 4)
                HStack { ReportMetric(label: "OWN", value: assetsTotal); ReportMetric(label: "OWE", value: debtsTotal) }.listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            // Plain values read here, in the body: a Chart reading the stored snapshots inside its own closure isn't
            // tracked by SwiftUI, so an updated snapshot (this month's, after an edit) would leave a stale point.
            let trend = snapshots.suffix(24).map { (month: $0.month, value: $0.netWorth) }
            if trend.count > 1 {
                Section("Trend") {
                    Chart(trend, id: \.month) { point in
                        LineMark(x: .value("Month", point.month, unit: .month), y: .value("Net worth", point.value))
                        PointMark(x: .value("Month", point.month, unit: .month), y: .value("Net worth", point.value))
                    }.foregroundStyle(Color.marginInk).frame(height: 160)
                }
            }
            Section {
                ForEach(assets) { asset in
                    Button { editing = asset } label: { HStack { Label(asset.name, systemImage: Self.icon(asset.kind)); Spacer(); Text(asset.value.money).bold() } }.buttonStyle(.plain)
                }.onDelete { offsets in offsets.map { assets[$0] }.forEach(context.delete); try? context.save() }
                ForEach(connectedAssets) { account in
                    HStack { Label(account.name, systemImage: "building.columns"); Text("•••• \(account.mask)").font(.caption).foregroundStyle(.secondary); Spacer(); Text(account.balanceText).bold() }
                }
                Button { adding = true } label: { Label("Add something you own", systemImage: "plus.circle.fill") }
            } header: { Text("Own") } footer: { Text("Cash, savings, retirement, home, vehicles. Connected balances are the latest your bank has shared, usually once a day, without pending activity.") }
            Section {
                ForEach(debts.filter { $0.balance > 0.005 }) { debt in
                    HStack { Label(debt.name, systemImage: debt.kind == "loan" ? "doc.text" : "creditcard"); Spacer(); Text(debt.balance.money).bold() }
                }
                ForEach(connectedDebts) { account in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack { Label(account.name, systemImage: "building.columns"); Spacer(); Text(account.balanceText).bold() }
                        if let name = same[account.id] { Text("This looks like your \(name). It isn’t counted until you choose below.").font(.caption).foregroundStyle(Color.marginCoral) }
                        let unlinked = debts.filter { $0.linkedAccountID == nil }
                        if unlinked.isEmpty { Button("Add to my payoff plan") { track(account) }.font(.caption.bold()).disabled(account.currentBalance == nil) }
                        else {
                            Menu("Add to my payoff plan") {
                                // A debt already entered by hand: link it instead of counting it twice.
                                ForEach(unlinked) { debt in Button("It’s my \(debt.name)") { link(debt, to: account) } }
                                Button("Add as a new debt") { track(account) }.disabled(account.currentBalance == nil)
                            }.font(.caption.bold())
                        }
                    }
                }
                NavigationLink("Debt payoff plan") { DebtPayoffView() }
            } header: { Text("Owe") }
            if bank.connections.flatMap(\.accounts).contains(where: { $0.currency != "USD" }) {
                Section { Text("Totals use USD. Accounts in other currencies are shown under Bank accounts.").font(.caption) }
            }
            if balanceUnavailable { Section { Text(bank.isConfigured ? "A connected bank’s latest balance is unavailable. This month’s snapshot will update when it returns; if the bank needs you to log in again, reconnect it under Bank accounts."
                                                  : "Your connected bank balances aren’t included. Sign in from Settings to load them; this month’s snapshot will update then.").font(.caption) } }
            if let error = bank.errorMessage { Section { Text(error).font(.caption).foregroundStyle(.secondary) } }
        }
        .numberPadDone().navigationTitle("Net worth")
        .task {
            balancesKnown = false; loaded = false
            let wasConfigured = bank.isConfigured
            await bank.load(refresh: true)
            // Without a working bank connection, connected balances are unknown: show what's known but don't record it
            // (unless nothing here depends on the bank).
            let reached = bank.isConfigured && bank.hasLoaded && bank.errorMessage == nil
            let hasImports = ((try? context.fetchCount(FetchDescriptor<Transaction>(predicate: #Predicate { $0.externalAccountID != nil }))) ?? 0) > 0
            if reached { releaseGoneLinks(); followBankBalances() }
            balancesKnown = reached || ((!wasConfigured || MarginService.lastKnownConnected == false) && !BankLinks.balancesExpected(lastKnownConnected: MarginService.lastKnownConnected, hasImports: hasImports,
                                                                                      hasLinkedDebt: debts.contains { $0.linkedAccountID != nil }))
            loaded = true
            recordSnapshot(into: removeDuplicateSnapshots())
        }
        .onChange(of: [assetsTotal, debtsTotal]) { recordSnapshot(into: currentSnapshot) }
        .sheet(isPresented: $adding) { AssetEditView(asset: nil) }
        .sheet(item: $editing) { AssetEditView(asset: $0) }
    }

    private var thisMonthKey: String { Calendar.books.monthKey(for: .now) }
    private var currentSnapshot: NetWorthSnapshot? { snapshots.last { $0.monthKey == thisMonthKey } }
    private var previousSnapshot: NetWorthSnapshot? { snapshots.last { $0.monthKey < thisMonthKey } }
    private var monthChange: Double? { previousSnapshot.map { (assetsTotal - debtsTotal) - $0.netWorth } }

    static func icon(_ kind: String) -> String {
        switch kind { case "investment": "chart.line.uptrend.xyaxis"; case "property": "house.fill"; case "vehicle": "car.fill"; case "cash": "banknote.fill"; default: "square.stack.fill" }
    }

    /// Debts that follow a connected account take its latest balance.
    private func followBankBalances() {
        let byID = Dictionary(connectedAccounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var changed = false
        for debt in debts {
            guard let id = debt.linkedAccountID, let balance = byID[id]?.currentBalance, abs(balance - debt.balance) > 0.005 else { continue }
            // Only the balance: a drop could be a refund or a transfer, so payments are recorded in Debt payoff.
            debt.balance = max(0, balance); changed = true
        }
        if changed { try? context.save() }
    }
    /// A reconnected bank's accounts have new ids. A debt whose account is gone keeps its balance and stops following it;
    /// "It's my …" below links it to the new one (never guessed: two cards can have the same name).
    private func releaseGoneLinks() {
        // A connection just made may not have its accounts yet; an incomplete list says nothing about what's gone.
        guard bank.connections.allSatisfy({ !$0.accounts.isEmpty }) else { return }
        let live = BankAccountOwners.live(in: bank.connections)
        let gone = debts.filter { debt in debt.linkedAccountID.map { !live.contains($0) } ?? false }
        guard !gone.isEmpty else { return }
        gone.forEach { $0.linkedAccountID = nil }
        try? context.save()
    }
    private func link(_ debt: Debt, to account: BankAccountDTO) {
        debt.linkedAccountID = account.id
        if let balance = account.currentBalance { debt.balance = max(0, balance) }
        FinanceSettings.current(in: context).debtOrderKey = ""   // its balance may have changed: re-set the strategy's order
        try? context.save()
    }
    private func track(_ account: BankAccountDTO) {
        guard let balance = account.currentBalance else { return }
        context.insert(Debt(name: account.name, kind: account.type == "loan" ? "loan" : "card", balance: max(0, balance), apr: 0, minimumPayment: 0,
                            customRank: (debts.map(\.customRank).max() ?? -1) + 1, linkedAccountID: account.id))
        try? context.save()
    }
    /// Two devices can each start a month's snapshot: keep the most recently updated one per month.
    /// Keeps the newest snapshot per month and returns this month's survivor (the @Query array still lists the
    /// deleted ones until it refreshes, and a change to a deleted model is lost).
    private func removeDuplicateSnapshots() -> NetWorthSnapshot? {
        var changed = false
        var survivor: NetWorthSnapshot?
        for group in Dictionary(grouping: snapshots, by: \.monthKey).values {
            let sorted = group.sorted { $0.updatedAt > $1.updatedAt }
            if sorted.first?.monthKey == thisMonthKey { survivor = sorted.first }
            sorted.dropFirst().forEach { context.delete($0); changed = true }
        }
        if changed { try? context.save() }
        return survivor
    }
    /// Keeps one snapshot for this month, updated to the latest totals.
    private func recordSnapshot(into current: NetWorthSnapshot?) {
        let owned = assetsTotal, owed = debtsTotal
        guard balancesKnown, !missingBalances, current != nil || !snapshots.isEmpty || owned != 0 || owed != 0 else { return }
        if let snapshot = current {
            guard abs(snapshot.assets - owned) > 0.005 || abs(snapshot.debts - owed) > 0.005 else { return }
            snapshot.assets = owned; snapshot.debts = owed; snapshot.updatedAt = .now
        } else {
            context.insert(NetWorthSnapshot(monthStart: Calendar.books.startOfMonth(for: .now), assets: owned, debts: owed))
        }
        try? context.save()
    }
}

private struct AssetEditView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    let asset: Asset?
    @State private var name = ""; @State private var kind = "cash"; @State private var value = ""
    /// What the asset had when the sheet opened.
    @State private var shown: (name: String, kind: String, value: String)?
    @State private var recorded = false; @State private var problem: String?

    private var amount: Double? { planningNumber(value) }
    /// iCloud can take this record away while the sheet is open; reading it then could crash.
    var body: some View {
        if let asset, asset.modelContext == nil || asset.isDeleted { Color.clear.onAppear { dismiss() } } else { form }
    }
    private var form: some View { NavigationStack { Form {
        TextField("Name (e.g. Savings, 401(k), Home)", text: $name)
        Picker("Type", selection: $kind) { Text("Cash & savings").tag("cash"); Text("Investments & retirement").tag("investment"); Text("Home or property").tag("property"); Text("Vehicle").tag("vehicle"); Text("Other").tag("other") }
        LabeledContent("Value") { TextField("0", text: $value).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
    }.numberPadDone().navigationTitle(asset?.name ?? "Add asset").saveProblem($problem)
     .onAppear { if let asset, shown == nil { name = asset.name; kind = asset.kind; value = String(format: "%.2f", asset.value); shown = (name, kind, value) } }
     .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
            Button("Save") {
                if let asset, asset.modelContext == nil || asset.isDeleted { dismiss(); return }
                // What the person left alone takes what the asset has now: another device may have changed it while this was open.
                if let asset, let shown {
                    if name == shown.name { name = asset.name }
                    if kind == shown.kind { kind = asset.kind }
                    if value == shown.value { value = String(format: "%.2f", asset.value) }
                    self.shown = (asset.name, asset.kind, String(format: "%.2f", asset.value))
                }
                guard let amount else { return }
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                if let asset { asset.name = trimmed; asset.kind = kind; asset.value = amount } else {
                    guard !recorded else { return }     // a second tap while the sheet closes
                    recorded = true; context.insert(Asset(name: trimmed, kind: kind, value: amount))
                }
                problem = BudgetEditor.saveProblem(context); if problem == nil { dismiss() } else { recorded = false }
            }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || amount == nil)
        }
     } } }
}
