import SwiftUI
import SwiftData
import CryptoKit
#if canImport(LinkKit)
import LinkKit
#endif

struct BankAccountDTO: Codable, Identifiable {
    let id: String
    let name: String
    let officialName: String?
    let type: String
    let subtype: String?
    let mask: String
    let currentBalance: Double?
    let availableBalance: Double?
    let currency: String
    var balanceText: String { currentBalance.map { $0.formatted(.currency(code: currency)) } ?? "Unavailable" }
    /// What can be spent: pending activity is already taken off, as in the bank's own app. For a card it's the credit that's left, which isn't money.
    var availableText: String? { type == "depository" ? availableBalance.map { $0.formatted(.currency(code: currency)) } : nil }
}
/// Whether each connected account is Business or Personal, by its id and `mask:`. Kept on the device, where the screens read it, and in
/// the synced settings, so another device doesn't take a business account for a personal one.
enum BankScopes {
    static let key = "margin.bankAccountScopes"
    static func values(_ text: String) -> [String: String] { (try? JSONDecoder().decode([String: String].self, from: Data(text.utf8))) ?? [:] }
    static func text(_ values: [String: String]) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(values)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
    /// Where both say something, the first does.
    static func merged(_ text: String, under other: String) -> String {
        let all = values(text).merging(values(other)) { mine, _ in mine }
        return all.isEmpty ? text : self.text(all)
    }
    @MainActor static func share(in context: ModelContext, store: UserDefaults = .standard) {
        guard let settings = FinanceSettings.pick(BudgetEditor.all(FinanceSettings.self, context)) else { return }
        let here = store.string(forKey: key) ?? "{}", all = merged(settings.bankScopes, under: here)
        guard !values(all).isEmpty else { return }
        if values(here) != values(all) { store.set(all, forKey: key) }
        if values(settings.bankScopes) != values(all) { settings.bankScopes = all; try? context.save() }
    }
}
struct BankConnectionDTO: Codable, Identifiable {
    var id: String { itemId }
    let itemId: String
    let institutionName: String
    let accounts: [BankAccountDTO]
    let linkedAt: String
    let lastSyncedAt: String?
    let requiresAttention: Bool
    /// Set after asking for fresh balances: this bank couldn't be reached, so these are the last saved ones.
    let balancesStale: Bool?
}
struct ImportedBankTransaction: Codable, Identifiable {
    let id: String
    let accountId: String
    let name: String
    let amount: Double
    let currency: String?
    let date: String
    let pending: Bool
    let category: String
    /// The connection it came from; filled in here, the service doesn't send it.
    var itemId: String?
}
private struct ConnectionsResponse: Codable { let connections: [BankConnectionDTO] }
private struct LinkTokenResponse: Codable { let linkToken: String; let expiration: String }
private struct ExchangeResponse: Codable { let itemId: String; let institutionName: String; let accounts: [BankAccountDTO] }
private struct SortResponse: Codable { let sorted: [SortedTransaction] }
private struct SyncResponse: Codable { let added: Int; let modified: Int; let removed: Int; let transactions: [ImportedBankTransaction]; let hasMore: Bool? }

/// Synced transactions waiting for review, kept on this device so the badge and the list survive a restart without asking
/// the bank again. Belongs to one signed-in person; removed on sign-out.
private struct BankReviewCache: Codable {
    var owner: String
    var transactions: [ImportedBankTransaction] = []
    /// Banks that need the person to log in again.
    var needLogin: [String] = []
    /// What Claude suggested for them, so it isn't asked twice. Missing from files saved before it could be.
    var sorted: [String: SortedTransaction]?

    private static var file: URL? { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appending(path: "bank-review.json") }
    static func load(owner: String) -> BankReviewCache? {
        guard let file, let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Self.self, from: data), saved.owner == owner else { return nil }
        return saved
    }
    /// False when it couldn't be written (before the phone's first unlock after a restart, for one).
    @discardableResult func save() -> Bool {
        guard var file = Self.file, let data = try? JSONEncoder().encode(self), (try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil else { return false }
        var values = URLResourceValues(); values.isExcludedFromBackup = true; try? file.setResourceValues(values)
        return true
    }
    static func delete() { if let file { try? FileManager.default.removeItem(at: file) } }
}

/// Which connection each bank account was last listed under, so an account missing from one answer isn't taken for gone while
/// its bank is still connected. On this device only.
@MainActor enum BankAccountOwners {
    private static let key = "margin.bankAccountOwners"
    private static var known: [String: String] { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
    static func remember(_ accounts: [(id: String, itemId: String)]) {
        let before = known, now = before.merging(accounts.map { ($0.id, $0.itemId) }) { _, new in new }
        if now != before { UserDefaults.standard.set(now, forKey: key) }
    }
    static func forget() { UserDefaults.standard.removeObject(forKey: key) }
    /// Accounts these connections still have. One the bank left out counts as gone only when it has just answered for itself:
    /// saved lists, and an older service's, can be short.
    static func live(in connections: [BankConnectionDTO]) -> Set<String> {
        BankLinks.liveAccounts(listed: connections.map { ($0.itemId, $0.accounts.map(\.id), $0.balancesStale == false) }, owners: known)
    }
}

@MainActor final class BankSyncViewModel: ObservableObject {
    /// The one behind Bank accounts, the review list and its badge. (Net worth uses its own, for balances only.)
    static let shared = BankSyncViewModel(keepsReview: true)
    nonisolated static let autoSyncKey = "margin.autoBankSync"
    /// The person allowed Claude to sort what's waiting. Theirs, so it goes when they sign out.
    nonisolated static let sortingKey = "margin.aiSorting"
    nonisolated static let refreshTaskID = "com.mattbrown.margin.bankrefresh"
    private static let lastSuccessKey = "margin.bankAutoSyncedAt", lastAttemptKey = "margin.bankAutoSyncTriedAt", signedOutKey = "margin.bankSignedOut"

    private let keepsReview: Bool
    init(keepsReview: Bool = false) { self.keepsReview = keepsReview; if keepsReview { startSession() } }

    @Published private(set) var needLogin: [String] = []
    /// Claude's suggestions for what's waiting, by transaction.
    @Published var sorted: [String: SortedTransaction] = [:]
    @Published private(set) var isSorting = false
    @Published private(set) var sortProblem: String?
    /// Asked about already, so one that gets no usable answer isn't asked about over and over.
    private var asked: Set<String> = []
    private var isAutoSyncing = false
    /// Goes up when a sync has brought both new transactions and the balances that go with them.
    @Published private(set) var syncStamp = 0
    private var justSynced: Set<String> = []
    /// The connections synced since this was last asked, whose balances and transactions are from the same moment.
    func takeSynced() -> Set<String> { defer { justSynced = [] }; return justSynced }
    /// Connections disconnected here. An answer that was already on its way must not bring them back.
    private var disconnected: Set<String> = []
    @Published var connections: [BankConnectionDTO] = []
    @Published var reviewTransactions: [ImportedBankTransaction] = []
    @Published var isWorking = false
    @Published var errorMessage: String?
    @Published var linkToken: String?
    /// `connections` is what the service last reported, not an empty list because nothing has loaded.
    private(set) var hasLoaded = false

    private var api: MarginAPI? { MarginAPI.signedIn() }
    var isConfigured: Bool { api != nil }
    /// Banks are connected, but the session ran out (it lasts 30 days), so nothing new can arrive. Not after signing out on purpose.
    var needsSignIn: Bool { api == nil && MarginService.baseURL != nil && MarginService.lastKnownConnected == true && !UserDefaults.standard.bool(forKey: Self.signedOutKey) }
    /// Connections as the service reports them (clearing the list on sign-out says nothing about them).
    private func received(_ all: [BankConnectionDTO]) {
        let latest = all.filter { !disconnected.contains($0.itemId) }
        connections = latest; hasLoaded = true; MarginService.lastKnownConnected = !latest.isEmpty
        needLogin = latest.filter(\.requiresAttention).map(\.institutionName)
        // A bank disconnected on another device takes its waiting items with it. An account the bank didn't list this time
        // says nothing: a service whose balance lookup failed only knows the accounts that had activity.
        let live = Set(latest.map(\.itemId))
        // Items an older version kept don't say which bank they're from; those go by account, once every bank lists its own.
        let accounts = latest.allSatisfy { !$0.accounts.isEmpty } ? Set(latest.flatMap(\.accounts).map(\.id)) : nil
        reviewTransactions.removeAll { waiting in waiting.itemId.map { !live.contains($0) } ?? accounts.map { !$0.contains(waiting.accountId) } ?? false }
        BankAccountOwners.remember(latest.flatMap { connection in connection.accounts.map { ($0.id, connection.itemId) } })
        saveReview()
    }
    @discardableResult private func saveReview() -> Bool {
        guard keepsReview, let owner = SessionTokenStore().userID() else { return false }
        return BankReviewCache(owner: owner, transactions: reviewTransactions, needLogin: needLogin, sorted: sorted).save()
    }
    /// Starts over for whoever is signed in now, with what was waiting for them on this device.
    private func startSession() {
        let token = api?.sessionToken
        connections = []; reviewTransactions = []; needLogin = []; sorted = [:]; asked = []; justSynced = []; sortProblem = nil; errorMessage = nil; hasLoaded = false; loadedSession = token
        guard keepsReview, token != nil, let owner = SessionTokenStore().userID() else { return }
        UserDefaults.standard.removeObject(forKey: Self.signedOutKey)
        if let saved = BankReviewCache.load(owner: owner) { reviewTransactions = saved.transactions; needLogin = saved.needLogin; sorted = saved.sorted ?? [:] }
        else { UserDefaults.standard.removeObject(forKey: Self.lastSuccessKey); UserDefaults.standard.removeObject(forKey: Self.lastAttemptKey) }
    }
    /// The person signed out (or deleted the account): nothing of theirs stays here.
    func signedOut() {
        BankReviewCache.delete()
        [Self.lastSuccessKey, Self.lastAttemptKey, Self.sortingKey].forEach(UserDefaults.standard.removeObject)
        BankAccountOwners.forget()
        UserDefaults.standard.set(true, forKey: Self.signedOutKey)
        linkToken = nil; repairingItemID = nil
        startSession()
    }
    /// Someone signed in: from here on, a session that runs out says so.
    static func signedIn() { UserDefaults.standard.removeObject(forKey: signedOutKey) }
    /// The session ran out. What's waiting is hidden until they sign in again.
    func sessionEnded() { startSession() }

    /// Set while Plaid Link runs in update mode to repair an existing connection's login.
    private var repairingItemID: String?
    private var loadedSession: String?

    /// - Parameter refresh: ask the banks for their latest balances rather than the ones saved at the last sync.
    func load(refresh: Bool = false) async {
        objectWillChange.send()   // sign-in state may have changed while this screen was hidden
        let currentAPI = api
        if loadedSession != currentAPI?.sessionToken { startSession() }
        guard let currentAPI else { return }
        await work {
            let latest = try await currentAPI.request("/v1/plaid/accounts", query: refresh ? [URLQueryItem(name: "refresh", value: "1")] : [], as: ConnectionsResponse.self)
            guard currentAPI.sessionToken == self.api?.sessionToken else { return }
            self.received(latest.connections)
        }
        if api == nil { startSession() }
    }

    /// Looks for new bank transactions by itself: when the app is opened, and now and then in the background. They only
    /// ever go to the review list. Failures are silent and tried again later: this is a convenience, not a warning light.
    func autoSync() async {
        let store = UserDefaults.standard
        if api == nil, loadedSession != nil { startSession() }   // the session ran out while the app was open
        guard keepsReview, !isAutoSyncing, !isWorking, let currentAPI = api,
              BankReview.shouldSync(enabled: store.object(forKey: Self.autoSyncKey) as? Bool ?? true, signedIn: true, lastKnownConnected: MarginService.lastKnownConnected,
                                    lastSuccess: store.object(forKey: Self.lastSuccessKey) as? Date, lastAttempt: store.object(forKey: Self.lastAttemptKey) as? Date, now: .now) else { return }
        isAutoSyncing = true; defer { isAutoSyncing = false }
        if loadedSession != currentAPI.sessionToken { startSession() }
        store.set(Date.now, forKey: Self.lastAttemptKey)
        /// Signing out, or in as someone else, while an answer is on its way makes the answer nobody's.
        func isCurrent() -> Bool { currentAPI.sessionToken == api?.sessionToken && loadedSession == currentAPI.sessionToken }
        do {
            let latest = try await currentAPI.request("/v1/plaid/accounts", as: ConnectionsResponse.self).connections
            guard isCurrent() else { return }
            received(latest)
            var allWorked = true
            // A bank waiting for its login can't be synced until the person reconnects it; asking anyway would only fail.
            for connection in latest where !connection.requiresAttention && !disconnected.contains(connection.itemId) {
                do {
                    let synced = try await fetch(connection, using: currentAPI)
                    guard isCurrent() else { return }
                    keep(synced, for: connection)
                } catch { guard isCurrent(), !Task.isCancelled else { return }; allWorked = false }
            }
            // Balances and sync times changed, and a failed bank may have been marked as needing its login.
            if !latest.isEmpty, let fresh = try? await currentAPI.request("/v1/plaid/accounts", as: ConnectionsResponse.self).connections, isCurrent() { received(fresh); syncStamp += 1 }
            // Results that couldn't be kept don't count as a sync, so the next chance to look isn't skipped.
            if allWorked, isCurrent(), saveReview() { store.set(Date.now, forKey: Self.lastSuccessKey) }
        } catch { /* offline, asleep or signed out: try again another time */ }
    }

    /// A connection's saved transactions, after asking its bank for new ones. A very large first sync arrives in parts;
    /// keep going while the service says there's more (bounded).
    private func fetch(_ connection: BankConnectionDTO, using api: MarginAPI) async throws -> [ImportedBankTransaction] {
        var response = try await api.request("/v1/plaid/sync", method: "POST", body: ["itemId": connection.itemId], as: SyncResponse.self)
        for _ in 0..<10 where response.hasMore == true {
            response = try await api.request("/v1/plaid/sync", method: "POST", body: ["itemId": connection.itemId], as: SyncResponse.self)
        }
        return response.transactions
    }
    /// Keeps other connections' items waiting in review; replaces only this connection's.
    private func keep(_ synced: [ImportedBankTransaction], for connection: BankConnectionDTO) {
        guard !disconnected.contains(connection.itemId) else { return }
        let accountIDs = Set(connection.accounts.map(\.id)).union(synced.map(\.accountId))
        // One the bank has since corrected is sorted again, and suggestions for those it took back go.
        let before = Dictionary(reviewTransactions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for tx in synced where before[tx.id].map({ $0.name != tx.name || $0.amount != tx.amount }) == true { forgetSorting(tx.id) }
        reviewTransactions = reviewTransactions.filter { $0.itemId != connection.itemId && !accountIDs.contains($0.accountId) }
            + synced.map { var tx = $0; tx.itemId = connection.itemId; return tx }
        justSynced.insert(connection.itemId)
        let waiting = Set(reviewTransactions.map(\.id))
        sorted = sorted.filter { waiting.contains($0.key) }
        saveReview()
    }
    private func forgetSorting(_ id: String) { sorted[id] = nil; asked.subtract(["personal", "business"].map { Self.askedKey(id, $0) }) }
    private static func askedKey(_ id: String, _ ledger: String) -> String { "\(ledger)|\(id)" }
    func wasAsked(_ id: String, ledger: String) -> Bool { asked.contains(Self.askedKey(id, ledger)) }
    /// Another try, after a failure or when the screen opens again.
    func retrySorting() { if sortProblem != nil { sortProblem = nil } }

    /// Asks Claude, through the service, what these waiting transactions are. Only their ids and ledgers are sent from here:
    /// the service already has the rest. They stay waiting, now with a suggestion.
    func sort(_ waiting: [(id: String, ledger: String)], personalCategories: [String], examples: [(description: String, amount: Double, type: String)]) async {
        guard keepsReview, !isSorting, !waiting.isEmpty, let api else { return }
        isSorting = true; sortProblem = nil
        var answers: [SortedTransaction] = [], problem: String?
        do {
            let body: [String: Any] = ["transactions": waiting.map { ["id": $0.id, "ledger": $0.ledger] }, "personalCategories": BankSorting.names(personalCategories),
                                       "businessCategories": businessCategoryNames, "incomeTypes": IncomeTypes.all,
                                       "examples": examples.map { ["description": String($0.description.prefix(100)), "amount": $0.amount, "type": $0.type] as [String: Any] }]
            answers = try await api.request("/v1/sort", method: "POST", body: body, timeout: 60, as: SortResponse.self).sorted
        } catch { problem = error.localizedDescription }
        isSorting = false
        // Signing out, or in as someone else, meanwhile makes the answer nobody's.
        guard api.sessionToken == self.api?.sessionToken, loadedSession == api.sessionToken else { return }
        sortProblem = problem
        guard problem == nil else { return }
        asked.formUnion(waiting.map { Self.askedKey($0.id, $0.ledger) })
        let still = Set(reviewTransactions.map(\.id))
        sorted.merge(answers.filter { still.contains($0.id) }.map { ($0.id, $0) }) { _, new in new }
        saveReview()
    }
    func beginLink(repairing connection: BankConnectionDTO? = nil) async {
        guard let api else { errorMessage = "Sign in with Apple in Settings before connecting a bank."; return }
        repairingItemID = connection?.itemId
        let body: [String: Any] = connection.map { ["itemId": $0.itemId] } ?? [:]
        await work { self.linkToken = try await api.request("/v1/plaid/link-token", method: "POST", body: body, as: LinkTokenResponse.self).linkToken }
    }
    func cancelLink() { linkToken = nil; repairingItemID = nil }
    /// Called when Plaid Link succeeds. Update mode repairs an existing Item, so there is nothing to exchange.
    func completeLink(publicToken: String, institutionName: String) async {
        linkToken = nil
        let repaired = repairingItemID; repairingItemID = nil
        guard let api else { errorMessage = Self.sessionEnded; return }
        if let repaired {
            // Gone meanwhile: another device disconnected it.
            guard let connection = connections.first(where: { $0.itemId == repaired }) else { errorMessage = "That bank is no longer connected. Connect it again to keep importing."; return }
            await sync(connection); return
        }
        await work {
            do { _ = try await api.request("/v1/plaid/exchange", method: "POST", body: ["publicToken": publicToken, "institutionName": institutionName], as: ExchangeResponse.self) }
            catch {
                // It may have been connected all the same (the reply was lost), or by another device: show what there is.
                if let fresh = try? await api.request("/v1/plaid/accounts", as: ConnectionsResponse.self).connections, api.sessionToken == self.api?.sessionToken { self.received(fresh) }
                throw error
            }
            self.received(try await api.request("/v1/plaid/accounts", as: ConnectionsResponse.self).connections)
        }
    }
    func sync(_ connection: BankConnectionDTO) async {
        guard let api else { errorMessage = Self.sessionEnded; return }
        await work {
            let synced = try await self.fetch(connection, using: api)
            guard api.sessionToken == self.api?.sessionToken else { return }
            self.keep(synced, for: connection)
        }
        // Refresh either way: balances change after a sync, and a failed sync may have flagged the login.
        if let fresh = try? await api.request("/v1/plaid/accounts", as: ConnectionsResponse.self).connections, api.sessionToken == self.api?.sessionToken { received(fresh); syncStamp += 1 }
    }
    func disconnect(_ connection: BankConnectionDTO) async {
        guard let api else { errorMessage = Self.sessionEnded; return }
        struct Result: Codable { let disconnected: Bool }
        await work {
            // Not found: another device disconnected it, or did here and the reply was lost. Either way it's gone.
            do { _ = try await api.request("/v1/plaid/connections/\(connection.itemId)", method: "DELETE", as: Result.self) }
            catch let error as MarginAPIError where error.code == "CONNECTION_NOT_FOUND" {}
            let accountIDs = Set(connection.accounts.map(\.id))
            self.disconnected.insert(connection.itemId)
            self.reviewTransactions.removeAll { $0.itemId == connection.itemId || accountIDs.contains($0.accountId) }; self.received(self.connections)
        }
    }
    private static let sessionEnded = "Your session ended. Sign in again in Settings."
    private func work(_ action: @escaping () async throws -> Void) async {
        isWorking = true; errorMessage = nil
        do { try await action() } catch { errorMessage = error.localizedDescription }
        isWorking = false
    }
}

struct BankAccountsView: View {
    @SwiftUI.Environment(\.modelContext) private var context
    @Query private var existing: [Transaction]
    @ObservedObject private var model = BankSyncViewModel.shared
    @AppStorage(BankSyncViewModel.autoSyncKey) private var autoSync = true
    @Query private var categories: [BudgetCategory]
    @Query private var rules: [MerchantRule]
    @Query private var debts: [Debt]
    @Query private var lineChanges: [LineChange]
    @Query private var financeSettings: [FinanceSettings]
    @AppStorage("margin.bankAccountScopes") private var accountScopesJSON = "{}"
    @AppStorage("margin.bankSkippedTransactionIDs") private var skippedJSON = "[]"
    @State private var reviewScopes: [String: String] = [:]
    @State private var reviewIncomeKinds: [String: String] = [:]
    @State private var reviewCategories: [String: String] = [:]
    @State private var reviewIncomeTypes: [String: String] = [:]
    @AppStorage(BankSyncViewModel.sortingKey) private var aiSorting = false
    @State private var confirmingSorting = false
    /// The job each review item is tied to. An explicit "Not linked" is stored as `.some(nil)`.
    @State private var reviewJobs: [String: UUID?] = [:]
    @State private var reviewSplits: [String: SplitDraft] = [:]
    @State private var reviewExtras: Set<String> = []
    @State private var pendingDisconnect: BankConnectionDTO?
    /// A first sync can bring in hundreds of transactions. Cards for all of them at once froze the screen until iOS closed the app.
    private static let reviewPage = 25
    @State private var reviewLimit = reviewPage

    private var trackingStart: String { TrackingStart.day(FinanceSettings.pick(financeSettings)?.trackingStart) }
    /// Only transactions that still need a decision: from the day tracking starts, not yet imported and not skipped. Newest first, whichever bank they're from.
    private var awaitingReview: [ImportedBankTransaction] {
        let imported = Set(existing.compactMap(\.externalID)), skipped = skippedIDs, start = trackingStart
        return model.reviewTransactions.filter { TrackingStart.includes($0.date, from: start) && !imported.contains($0.id) && !skipped.contains($0.id) }.sorted { $0.date > $1.date }
    }
    /// What every review card needs from the budget, worked out once for all of them: each card, and each choice in its menus,
    /// used to work it out again.
    private struct ReviewLookup {
        var personal: [String], rules: [MerchantRuleInfo]
        var jobs: [Transaction], transferred: Set<UUID>
        var entries: [(entry: Transaction, amount: Double, date: Date, externalID: String?)]
        /// What each of Plaid's guesses is called in this budget now.
        var starterLines: [String: String]
        func options(for scope: String) -> [String] { scope == "business" ? businessCategoryNames : personal }
    }
    private func reviewLookup() -> ReviewLookup {
        let personal = categories.inPlanOrder.map(\.name), live = Set(personal), history = lineChanges.history()
        // The starter line, or whatever it's been renamed to (or its entries moved to) since.
        let lines = ["Groceries", "Fuel", "Utilities", "Health", "Fun money", "Personal"].map { ($0, history.lineNow(for: $0, live: live) ?? history.lineNow(for: "Personal", live: live) ?? $0) }
        return ReviewLookup(personal: personal, rules: rules.map(\.info), jobs: linkableJobs,
                            transferred: Set(existing.filter { $0.isIncome && $0.incomeKind == "net" }.compactMap(\.jobID)),
                            entries: existing.filter { $0.incomeKind != OpeningMoney.kind }.map { ($0, abs($0.amount), $0.date, $0.externalID) }, starterLines: Dictionary(lines, uniquingKeysWith: { a, _ in a }))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Bank accounts").font(.largeTitle.bold())
                Text("Read-only connections. Stabilis never receives your bank password and cannot move money.").foregroundStyle(.secondary)
                if MarginService.baseURL == nil {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Secure service setup needed", systemImage: "lock.shield.fill").font(.headline)
                        Text("The app is ready for Plaid, but the MARGIN_API_BASE_URL build setting must point at your HTTPS service before a real bank login can open.").font(.subheadline).foregroundStyle(.secondary)
                    }.marginCard()
                } else if !model.isConfigured {
                    NavigationLink { AccountView() } label: {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(model.needsSignIn ? "Sign in again to keep checking your banks" : "Sign in to connect a bank", systemImage: "person.crop.circle.badge.plus").font(.headline)
                            Text("\(model.needsSignIn ? "For your security, signing in lasts 30 days. Your banks are still connected. " : "")Sign in with Apple in Settings. Your budget stays on your devices; only bank connections use the Stabilis service.").font(.subheadline).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).marginCard()
                    }.buttonStyle(.plain)
                }
                ForEach(model.connections) { connection in
                    VStack(alignment: .leading, spacing: 12) {
                        HStack { Image(systemName: "building.columns.fill"); Text(connection.institutionName).font(.headline); Spacer(); Menu { Button("Disconnect", role: .destructive) { pendingDisconnect = connection } } label: { Image(systemName: "ellipsis").padding(6) }.accessibilityLabel("More for \(connection.institutionName)") }
                        if connection.requiresAttention {
                            HStack { Label("Bank login needs attention", systemImage: "exclamationmark.triangle.fill").font(.subheadline.bold()).foregroundStyle(.orange); Spacer(); Button("Reconnect") { Task { await model.beginLink(repairing: connection) } }.buttonStyle(.bordered).disabled(model.isWorking) }
                        }
                        ForEach(connection.accounts) { account in
                            VStack(alignment: .leading, spacing: 7) {
                                HStack { VStack(alignment: .leading) { Text(account.name).bold(); Text("•••• \(account.mask) · \(account.subtype ?? account.type)").font(.caption).foregroundStyle(.secondary) }; Spacer()
                                    VStack(alignment: .trailing) {
                                        Text(account.balanceText).bold()
                                        if let available = account.availableText { Text("\(available) available").font(.caption).foregroundStyle(.secondary) }
                                    }
                                }
                                Picker("Ledger", selection: Binding(get: { accountScope(account.id) }, set: { setAccountScope(account.id, $0) })) {
                                    Text("Personal").tag("personal"); Text("Business").tag("business")
                                }.pickerStyle(.segmented)
                            }
                        }
                        Text("The bold balance leaves out pending activity. Banks usually update these about once a day.").font(.caption).foregroundStyle(.secondary)
                        Button { Task { await model.sync(connection) } } label: { Label("Sync transactions", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).tint(.marginInk).disabled(model.isWorking)
                    }.marginCard()
                }
                Button { Task { await model.beginLink() } } label: { Label(model.connections.isEmpty ? "Connect a bank" : "Connect another account", systemImage: "plus.circle.fill").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).tint(.marginInk).disabled(model.isWorking || !model.isConfigured)

                // Here, not under what may be a long list to review.
                if let error = model.errorMessage { Text(error).font(.subheadline).foregroundStyle(.red).marginCard() }
                if model.isWorking { ProgressView().frame(maxWidth: .infinity) }
                if model.isConfigured || !awaitingReview.isEmpty { StartingBalancesCard() }
                let awaiting = awaitingReview
                if model.isConfigured || !awaiting.isEmpty { sortingCard }
                if !awaiting.isEmpty {
                    let lookup = reviewLookup()
                    Text("Review before importing").font(.title2.bold())
                    Text("\(awaiting.count == 1 ? "1 transaction" : "\(awaiting.count.formatted()) transactions, newest first"). Pending ones stay out of your budget until they post.").font(.subheadline).foregroundStyle(.secondary).accessibilityIdentifier("reviewCount")
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(awaiting.prefix(reviewLimit)) { reviewCard($0, lookup) }
                        if awaiting.count > reviewLimit {
                            Button { reviewLimit += Self.reviewPage } label: { Label("Show \(min(Self.reviewPage, awaiting.count - reviewLimit)) more", systemImage: "chevron.down").frame(maxWidth: .infinity) }
                                .buttonStyle(.bordered).accessibilityIdentifier("showMoreReview")
                        }
                    }.onChange(of: unsorted(awaiting, lookup), initial: true) { _, unsorted in if !unsorted.isEmpty { sortMore(awaiting, lookup) } }
                }
                if model.isConfigured {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Check for new transactions automatically", isOn: $autoSync).font(.subheadline.bold()).accessibilityIdentifier("autoSync")
                        Text("When you open Stabilis, and sometimes in the background. New ones wait here for you; nothing is added to your budget until you import it.").font(.caption).foregroundStyle(.secondary)
                    }.marginCard()
                }
            }.padding()
        }.keepsSplitFieldInView().background(Color.marginCream.ignoresSafeArea()).task { model.retrySorting(); await model.load() }
        .alert("Let Claude sort your transactions?", isPresented: $confirmingSorting) {
            Button("Allow") { aiSorting = true }
            Button("Not now", role: .cancel) {}
        } message: {
            Text("Stabilis sends transactions waiting for review (description, amount, date, bank and account type), your category names and how you sorted earlier income to Claude, an AI model made by Anthropic. Descriptions can include the names of people who paid you. Long numbers, such as account numbers, are taken out first. Balances are never sent. You can turn this off at any time.")
        }
        #if canImport(LinkKit)
        .sheet(isPresented: Binding(get: { model.linkToken != nil }, set: { if !$0 { model.cancelLink() } })) {
            if let token = model.linkToken { PlaidLinkPresenter(linkToken: token) { publicToken, institution in Task { await model.completeLink(publicToken: publicToken, institutionName: institution) } } onExit: { message in model.cancelLink(); if let message { model.errorMessage = message } } }
        }
        #endif
        .confirmationDialog("Disconnect \(pendingDisconnect?.institutionName ?? "bank")?", isPresented: Binding(get: { pendingDisconnect != nil }, set: { if !$0 { pendingDisconnect = nil } }), titleVisibility: .visible) {
            // Taken now: closing the dialog clears it, and SwiftUI may do that before running the button.
            if let connection = pendingDisconnect { Button("Disconnect", role: .destructive) { Task { await disconnect(connection) } } }
        } message: { Text("Stabilis stops syncing this bank. Transactions you already imported stay in your ledger.") }
    }

    private func reviewCard(_ tx: ImportedBankTransaction, _ lookup: ReviewLookup) -> some View {
        let kind = reviewIncomeKind(tx, lookup), scope = reviewScope(tx), options = lookup.options(for: scope), category = reviewCategory(tx, lookup)
        let job = kind == "net" && tx.amount < 0 ? netJob(for: tx, lookup) : nil
        let suggestion = suggestion(for: tx, lookup), isTransfer = suggestion.map { $0.kind == "transfer" }
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                VStack(alignment: .leading) { Text(tx.name).bold(); Text("\(tx.date)\(tx.pending ? " · Pending" : "")").font(.caption).foregroundStyle(.secondary) }
                Spacer(); Text((tx.amount < 0 ? "+" : "") + abs(tx.amount).formatted(.currency(code: currency(of: tx)))).bold()
            }
            if currency(of: tx) != "USD" {
                Text("The ledger uses USD. Enter the converted amount manually.").font(.caption)
            }
            if let match = possibleDuplicate(of: tx, lookup) {
                Label("Possible duplicate of “\(match.title)” on \(match.date.formatted(date: .abbreviated, time: .omitted))", systemImage: "doc.on.doc").font(.caption.bold()).foregroundStyle(.orange)
            }
            if let suggestion, suggestion.kind != "transfer", !isChosen(tx, suggestion, category) {
                Label(suggestion.sure ? "Sorted by AI" : "AI’s best guess. Please check it.", systemImage: suggestion.sure ? "sparkles" : "questionmark.circle").font(.caption.bold())
                    .foregroundStyle(suggestion.sure ? Color.secondary : .orange).accessibilityIdentifier("aiNote")
            }
            if tx.amount > 0, isTransfer ?? (tx.category == "TRANSFER_OUT"), accountScope(tx.accountId) == "business" {
                Label("Looks like money moved out of the business, probably your Net transfer. Skip it: paying yourself isn’t a business expense.", systemImage: "arrow.left.arrow.right").font(.caption).foregroundStyle(.secondary)
            } else if tx.amount > 0, isTransfer ?? ["TRANSFER_OUT", "LOAN_PAYMENTS"].contains(tx.category) {
                Label("Looks like a transfer or card payment. Skip it if the purchases are already counted.", systemImage: "arrow.left.arrow.right").font(.caption).foregroundStyle(.secondary)
            }
            if tx.amount < 0, isTransfer ?? ["TRANSFER_IN", "LOAN_PAYMENTS"].contains(tx.category) {
                Label("Looks like a transfer between your own accounts or a card payment. Skip it unless a job paid you.", systemImage: "arrow.left.arrow.right").font(.caption).foregroundStyle(.secondary)
            }
            if tx.amount < 0 {
                Picker("Credit type", selection: Binding(get: { kind }, set: { reviewIncomeKinds[tx.id] = $0 })) {
                    Text("Gross → Business").tag("gross"); Text("Net → Personal").tag("net"); Text("Refund").tag("refund")
                }.pickerStyle(.segmented)
                if kind == "gross" { IncomeTypePicker(type: Binding(get: { reviewIncomeType(tx, lookup) }, set: { reviewIncomeTypes[tx.id] = $0 })) }
                if kind == "net", !lookup.jobs.isEmpty {
                    Picker("For job", selection: Binding(get: { job }, set: { reviewJobs[tx.id] = .some($0) })) {
                        Text("Not linked").tag(UUID?.none)
                        ForEach(lookup.jobs) { job in Text("\(job.title) · \(job.date.formatted(date: .abbreviated, time: .omitted))").tag(job.jobID) }
                    }
                }
            }
            if tx.amount > 0 || kind == "refund" {
                Picker("Ledger", selection: Binding(get: { scope }, set: { reviewScopes[tx.id] = $0; reviewCategories[tx.id] = nil; reviewSplits[tx.id] = nil })) {
                    Text("Personal").tag("personal"); Text("Business").tag("business")
                }.pickerStyle(.segmented)
                Picker("Category", selection: Binding(get: { category }, set: { reviewCategories[tx.id] = $0 })) {
                    ForEach(options, id: \.self) { Text($0).tag($0) }
                }
                SplitEditor(draft: Binding(get: { reviewSplits[tx.id] ?? SplitDraft() }, set: { reviewSplits[tx.id] = $0 }), total: abs(tx.amount), main: category, options: options)
                if scope == "personal", tx.amount > 0 {
                    Toggle("This was necessary", isOn: Binding(get: { !reviewExtras.contains(tx.id) }, set: { if $0 { reviewExtras.remove(tx.id) } else { reviewExtras.insert(tx.id) } }))
                }
                if scope == "business", !lookup.jobs.isEmpty {
                    Picker("For job", selection: Binding(get: { reviewJobs[tx.id] ?? nil }, set: { reviewJobs[tx.id] = .some($0) })) {
                        Text("Not tied to a job").tag(UUID?.none)
                        ForEach(lookup.jobs) { job in Text("\(job.title) · \(job.date.formatted(date: .abbreviated, time: .omitted))").tag(job.jobID) }
                    }
                }
            }
            HStack {
                Button("Skip") { skip(tx) }.buttonStyle(.bordered)
                Spacer()
                Button("Import") { importTransaction(tx) }.buttonStyle(.borderedProminent).tint(.marginInk).disabled(tx.pending || currency(of: tx) != "USD" || !splitIsValid(tx, lookup))
            }
        }.marginCard()
    }

    /// Debts that followed one of its accounts keep their balance and go back to being updated by hand.
    private func disconnect(_ connection: BankConnectionDTO) async {
        await model.disconnect(connection)
        guard !model.connections.contains(where: { $0.id == connection.id }), model.errorMessage == nil else { return }
        let accounts = Set(connection.accounts.map(\.id))
        for debt in debts where debt.linkedAccountID.map(accounts.contains) == true { debt.linkedAccountID = nil }
        try? context.save()
    }

    /// Maps Plaid's primary category onto one of the user's categories for the chosen ledger.
    private func suggestedCategory(_ plaidCategory: String, scope: String, _ lookup: ReviewLookup) -> String {
        let options = lookup.options(for: scope), guess: String
        if scope == "business" {
            switch plaidCategory { case "TRAVEL", "TRANSPORTATION": guess = "Travel"; case "FOOD_AND_DRINK": guess = "Meals"; case "GENERAL_SERVICES": guess = "Professional fees"; default: guess = "Other business" }
        } else {
            let line: String
            switch plaidCategory { case "FOOD_AND_DRINK": line = "Groceries"; case "TRANSPORTATION": line = "Fuel"; case "RENT_AND_UTILITIES": line = "Utilities"; case "MEDICAL": line = "Health"; case "ENTERTAINMENT": line = "Fun money"; default: line = "Personal" }
            guess = lookup.starterLines[line] ?? line
        }
        return options.contains(guess) ? guess : (options.first ?? guess)
    }
    private func reviewCategory(_ tx: ImportedBankTransaction, _ lookup: ReviewLookup) -> String {
        let scope = reviewScope(tx), options = lookup.options(for: scope)
        if let chosen = reviewCategories[tx.id], options.contains(chosen) { return chosen }
        // The category last used for this merchant beats a suggestion, and Claude's beats Plaid's guess.
        if let remembered = MerchantRules.category(for: tx.name, scope: scope, rules: lookup.rules, options: options) { return remembered }
        if let sorted = suggestion(for: tx, lookup), sorted.ledger == scope, let category = sorted.category, options.contains(category) { return category }
        return suggestedCategory(tx.category, scope: scope, lookup)
    }
    private func reviewIncomeType(_ tx: ImportedBankTransaction, _ lookup: ReviewLookup) -> String {
        if let chosen = reviewIncomeTypes[tx.id] { return chosen }
        return suggestion(for: tx, lookup).flatMap { $0.kind == "income" ? $0.category : nil } ?? IncomeTypes.unsorted
    }

    // MARK: Sorting with AI

    private var sortingCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { aiSorting }, set: { if $0 { confirmingSorting = true } else { aiSorting = false } })) { Label("Sort with AI", systemImage: "sparkles").font(.subheadline.bold()) }
                .accessibilityIdentifier("aiSorting")
            Text("Claude suggests a type for each payment and a category for each purchase waiting below. You check them, then import.").font(.caption).foregroundStyle(.secondary)
            if aiSorting, model.isSorting { HStack(spacing: 8) { ProgressView(); Text("Sorting your transactions…").font(.caption) } }
            if aiSorting, let problem = model.sortProblem {
                Text(problem).font(.caption).foregroundStyle(.red)
                Button("Try again") { model.retrySorting() }.font(.caption.bold()).buttonStyle(.bordered)
            }
        }.marginCard()
    }
    /// Claude's answer for this transaction, while it still fits the account's ledger and the budget's lines.
    private func suggestion(for tx: ImportedBankTransaction, _ lookup: ReviewLookup) -> SortedTransaction? {
        guard aiSorting, let sorted = model.sorted[tx.id], sorted.fits(ledger: accountScope(tx.accountId), incoming: tx.amount < 0, options: lookup.options(for: sorted.ledger)) else { return nil }
        return sorted
    }
    /// The person decided this one themselves, here or when they last filed this merchant, so the card doesn't show Claude's answer.
    private func isChosen(_ tx: ImportedBankTransaction, _ suggestion: SortedTransaction, _ category: String) -> Bool {
        if reviewScopes[tx.id] != nil || reviewIncomeKinds[tx.id] != nil { return true }
        switch suggestion.kind {
        case "income": return reviewIncomeTypes[tx.id] != nil
        case "pay": return false
        default: return reviewCategories[tx.id] != nil || category != suggestion.category
        }
    }
    /// Worth asking about: it can be imported, and neither an answer nor a remembered merchant covers it.
    private func needsSorting(_ tx: ImportedBankTransaction, _ lookup: ReviewLookup) -> Bool {
        guard !tx.pending, suggestion(for: tx, lookup) == nil, currency(of: tx) == "USD" else { return false }
        let ledger = accountScope(tx.accountId)
        return !model.wasAsked(tx.id, ledger: ledger) && (tx.amount < 0 || MerchantRules.category(for: tx.name, scope: ledger, rules: lookup.rules, options: lookup.options(for: ledger)) == nil)
    }
    /// Those on screen that still need it. Nothing while an answer is on its way or the last try failed.
    private func unsorted(_ awaiting: [ImportedBankTransaction], _ lookup: ReviewLookup) -> [String] {
        guard aiSorting, model.isConfigured, !model.isSorting, model.sortProblem == nil else { return [] }
        return awaiting.prefix(reviewLimit).filter { needsSorting($0, lookup) }.map { "\(accountScope($0.accountId))|\($0.id)" }
    }
    /// A full batch, newest first, so scrolling on or importing a few doesn't ask again each time.
    private func sortMore(_ awaiting: [ImportedBankTransaction], _ lookup: ReviewLookup) {
        let next = awaiting.lazy.filter { needsSorting($0, lookup) }.prefix(BankSorting.batch).map { (id: $0.id, ledger: accountScope($0.accountId)) }
        let examples = existing.filter { $0.isIncome && $0.incomeKind == "gross" && $0.externalName != nil && IncomeTypes.all.contains($0.category) }.sorted { $0.date > $1.date }
            .prefix(30).map { (description: $0.externalName ?? "", amount: $0.amount, type: $0.category) }
        let waiting = Array(next), personal = lookup.personal
        // Not tied to the screen: leaving it mid-answer would throw away an answer that's been paid for.
        Task { await model.sort(waiting, personalCategories: personal, examples: examples) }
    }
    /// Recent job payments an imported Net transfer can be attached to.
    private var linkableJobs: [Transaction] {
        let cutoff = Calendar.books.date(byAdding: .day, value: -90, to: .now) ?? .distantPast
        return existing.filter { $0.isIncome && $0.incomeKind == "gross" && $0.jobID != nil && $0.date >= cutoff }.sorted { $0.date > $1.date }
    }
    /// The job an imported Net transfer belongs to: the person's choice, else the recent job still waiting for a
    /// transfer whose Gross arrived closest before it. Leaving it unlinked would count that job's Net twice.
    private func netJob(for tx: ImportedBankTransaction, _ lookup: ReviewLookup) -> UUID? {
        if let chosen = reviewJobs[tx.id] { return chosen }
        guard let date = bankDay(tx.date) else { return nil }
        return lookup.jobs.filter { job in job.jobID.map { !lookup.transferred.contains($0) } == true && job.date <= date.addingTimeInterval(3 * 86_400) }
            .min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }?.jobID
    }

    /// Plaid ids change when a bank is reconnected, and manual entries have none, so also look for an
    /// existing entry with the same amount within three days.
    /// A bank date ("2026-10-01") as noon that day, not midnight: it stays the same calendar day (and month, and tax
    /// year) when the phone or another iCloud device is in a time zone up to 11 hours away. Imports are stored this way,
    /// so comparisons with them use it too.
    private func bankDay(_ text: String) -> Date? {
        ISO8601DateFormatter.marginDate.date(from: text).map { Calendar.books.date(bySettingHour: 12, minute: 0, second: 0, of: $0) ?? $0 }
    }
    /// A stable job id for a bank transaction: the same on every device (a name-based, version-5-style UUID).
    static func bankJobID(_ bankID: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(("margin.job." + bankID).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50; bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
    private func possibleDuplicate(of tx: ImportedBankTransaction, _ lookup: ReviewLookup) -> Transaction? {
        guard let date = bankDay(tx.date) else { return nil }
        return lookup.entries.first { abs($0.amount - abs(tx.amount)) < 0.005 && $0.externalID != tx.id && abs($0.date.timeIntervalSince(date)) <= 3 * 86_400 }?.entry
    }
    private var skippedIDs: Set<String> { Set((try? JSONDecoder().decode([String].self, from: Data(skippedJSON.utf8))) ?? []) }
    private func skip(_ tx: ImportedBankTransaction) {
        if let data = try? JSONEncoder().encode(Array(skippedIDs.union([tx.id])).sorted()), let value = String(data: data, encoding: .utf8) { skippedJSON = value }
    }
    private func currency(of tx: ImportedBankTransaction) -> String {
        tx.currency ?? model.connections.flatMap(\.accounts).first { $0.id == tx.accountId }?.currency ?? "USD"
    }
    private func splitIsValid(_ tx: ImportedBankTransaction, _ lookup: ReviewLookup) -> Bool {
        guard tx.amount > 0 || reviewIncomeKind(tx, lookup) == "refund" else { return true }     // income isn't split
        return (reviewSplits[tx.id] ?? SplitDraft()).isValid(total: abs(tx.amount), main: reviewCategory(tx, lookup))
    }
    private func importTransaction(_ imported: ImportedBankTransaction) {
        let lookup = reviewLookup()
        guard !imported.pending, currency(of: imported) == "USD", splitIsValid(imported, lookup), !existing.contains(where: { $0.externalID == imported.id }) else { return }
        let creditKind = imported.amount < 0 ? reviewIncomeKind(imported, lookup) : nil
        let date = bankDay(imported.date) ?? .now
        let tx: Transaction
        if let kind = creditKind, kind != "refund" {
            // The job id of an imported Gross (or a Net with no Gross) comes from the bank's transaction id, so a copy
            // imported on another device before iCloud syncs is the same job, and links made on either device agree.
            let jobID = kind == "net" ? (netJob(for: imported, lookup) ?? Self.bankJobID(imported.id)) : Self.bankJobID(imported.id)
            tx = Transaction(title: imported.name, amount: abs(imported.amount), date: date, category: kind == "gross" ? reviewIncomeType(imported, lookup) : "Owner transfer", isIncome: true, ledgerScope: kind == "gross" ? "business" : "personal", incomeKind: kind, jobID: jobID)
        } else {
            // A refund is stored as a negative expense so it reduces spending in its category.
            let scope = reviewScope(imported)
            tx = Transaction(title: imported.name, amount: creditKind == "refund" ? -abs(imported.amount) : imported.amount, date: date, category: reviewCategory(imported, lookup),
                             isEssential: !(scope == "personal" && imported.amount > 0 && reviewExtras.contains(imported.id)), ledgerScope: scope,
                             jobID: scope == "business" ? (reviewJobs[imported.id] ?? nil) : nil)
            tx.splitsJSON = reviewSplits[imported.id]?.stored(scope: scope, isRefund: creditKind == "refund")
        }
        tx.externalID = imported.id; tx.externalAccountID = imported.accountId; tx.externalName = imported.name; tx.isPending = false
        context.insert(tx)
        if !tx.isIncome, tx.splitsJSON == nil { MerchantRule.learn(title: imported.name, scope: tx.ledgerScope, category: tx.category, rules: rules, in: context) }
        try? context.save()
    }

    private var accountScopes: [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(accountScopesJSON.utf8))) ?? [:]
    }
    /// Plaid account ids change when a bank is reconnected, so the ledger choice is also remembered by mask.
    private func maskKey(_ accountID: String) -> String? {
        model.connections.flatMap(\.accounts).first { $0.id == accountID }.flatMap { $0.mask.isEmpty ? nil : "mask:\($0.mask)" }
    }
    private func accountScope(_ accountID: String) -> String { accountScopes[accountID] ?? maskKey(accountID).flatMap { accountScopes[$0] } ?? "personal" }
    /// The same from the saved choices, for a screen that has the account's mask.
    static func scope(of accountID: String, mask: String, in json: String) -> String {
        let saved = (try? JSONDecoder().decode([String: String].self, from: Data(json.utf8))) ?? [:]
        return saved[accountID] ?? (mask.isEmpty ? nil : saved["mask:\(mask)"]) ?? "personal"
    }
    private func setAccountScope(_ accountID: String, _ scope: String) {
        var values = accountScopes; values[accountID] = scope
        if let key = maskKey(accountID) { values[key] = scope }
        accountScopesJSON = BankScopes.text(values)
        FinanceSettings.current(in: context).bankScopes = accountScopesJSON
        if scope == "business" { OpeningBalances.stopCounting(accountID, in: context) }
        try? context.save()
    }
    private func reviewScope(_ transaction: ImportedBankTransaction) -> String { reviewScopes[transaction.id] ?? accountScope(transaction.accountId) }
    /// Claude's answer if there is one. Otherwise deposits Plaid marks as income or transfers default to Gross/Net by account;
    /// any other credit is a refund.
    private func reviewIncomeKind(_ transaction: ImportedBankTransaction, _ lookup: ReviewLookup) -> String {
        if let chosen = reviewIncomeKinds[transaction.id] { return chosen }
        if let kind = suggestion(for: transaction, lookup)?.creditKind { return kind }
        guard ["INCOME", "TRANSFER_IN"].contains(transaction.category) else { return "refund" }
        return accountScope(transaction.accountId) == "business" ? "gross" : "net"
    }
}

/// What a job payment was for.
struct IncomeTypePicker: View {
    @Binding var type: String
    var body: some View {
        Picker("Income type", selection: $type) { ForEach(IncomeTypes.options, id: \.self) { Text($0).tag($0) } }.accessibilityIdentifier("incomeType")
    }
}

/// Today's way in to the banks, with how many transactions wait for a decision.
struct BankCard: View {
    @ObservedObject private var bank = BankSyncViewModel.shared
    let ready: Int
    var body: some View {
        NavigationLink { BankAccountsView() } label: {
            HStack(spacing: 13) {
                Image(systemName: "building.columns.fill").frame(width: 42, height: 42).background(Color.marginLime.opacity(0.5), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Bank accounts").font(.headline)
                    Text(bank.needsSignIn ? "Sign in again to keep checking your banks" : bank.needLogin.isEmpty ? (ready > 0 ? "New transactions are ready for you" : "Connect and review imported transactions") : "\(bank.needLogin.joined(separator: ", ")) needs you to log in again").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if ready > 0 { Text("\(ready) to review").font(.caption.bold()).padding(.horizontal, 10).padding(.vertical, 5).background(Color.marginLime, in: Capsule()).accessibilityIdentifier("toReview") }
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.marginCard()
        }.buttonStyle(.plain)
    }
}

extension ISO8601DateFormatter {
    static let marginDate: DateFormatter = { let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"; return formatter }()
}

#if canImport(LinkKit)
struct PlaidLinkPresenter: UIViewControllerRepresentable {
    let linkToken: String
    let onSuccess: (String, String) -> Void
    let onExit: (String?) -> Void
    final class Coordinator { var session: PlaidLinkSession? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        DispatchQueue.main.async {
            let configuration = LinkTokenConfiguration(
                token: linkToken,
                onSuccess: { success in onSuccess(success.publicToken, success.metadata.institution.name) },
                onExit: { exit in onExit(exit.error.map { error in error.displayMessage.flatMap { $0.isEmpty ? nil : $0 } ?? error.errorMessage }) },
                onEvent: { _ in },
                onLoad: {}
            )
            do {
                let session = try Plaid.createPlaidLinkSession(configuration: configuration)
                context.coordinator.session = session
                session.open(using: .viewController(controller))
            } catch { onExit(error.localizedDescription) }
        }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}
#endif
