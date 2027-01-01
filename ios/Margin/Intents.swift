import AppIntents
import SwiftData
import WidgetKit

/// Publishes the latest safe-to-spend inputs to the widget through the shared App Group.
enum WidgetBridge {
    static func publish(_ snapshot: WidgetSnapshot) {
        snapshot.save(to: UserDefaults(suiteName: WidgetSnapshot.appGroup))
        reload()
    }
    static func reload() { WidgetCenter.shared.reloadAllTimelines() }

    /// Recomputes from the store (used by intents, which run without the app's views), publishes, and
    /// returns today's numbers.
    @MainActor @discardableResult
    static func publish(from context: ModelContext, now: Date = .now) throws -> SafeToSpend {
        let transactions = try context.fetch(FetchDescriptor<Transaction>()), categories = try context.fetch(FetchDescriptor<BudgetCategory>())
        let entries = transactions.ledgerEntries, lines = categories.map(\.planLine)
        let snapshot = NetAssignment.widgetSnapshot(entries: entries, categories: categories, allocations: try context.fetch(FetchDescriptor<NetAllocation>()), taxPayments: try context.fetch(FetchDescriptor<EstimatedTaxPayment>()),
                                                    settings: FinanceSettings.pick(try context.fetch(FetchDescriptor<FinanceSettings>())), now: now)
        publish(snapshot)
        return SafeToSpend.compute(entries: entries, lines: lines, funding: snapshot.funding, now: now)
    }
}

/// "Log $12 coffee in Stabilis": records a personal expense without opening the app.
struct LogExpenseIntent: AppIntent {
    static let title: LocalizedStringResource = "Log an Expense"
    static let description = IntentDescription("Records an expense in Stabilis and tells you what’s left to spend today.")
    /// Writes to the ledger (and iCloud), so it never runs from a locked phone.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Amount") var amount: Double
    @Parameter(title: "What was it?") var merchant: String
    @Parameter(title: "Category") var category: String?

    static var parameterSummary: some ParameterSummary { Summary("Log \(\.$amount) for \(\.$merchant)") { \.$category } }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let cents = (amount * 100).rounded() / 100
        guard cents > 0, cents < Double.largestMoney else { throw $amount.needsValueError("How much was it?") }
        // Its own context: an expense that couldn't be saved must not wait in the app's and be saved after the person repeats it.
        let context = ModelContext(MarginStore.shared); context.autosaveEnabled = false
        guard let (chosen, scope) = Self.resolveCategory(category, in: try context.fetch(FetchDescriptor<BudgetCategory>()), history: try context.fetch(FetchDescriptor<LineChange>()).history()) else {
            throw $category.needsValueError("Which category was it?")
        }
        let name = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        context.insert(Transaction(title: name.isEmpty ? chosen : name, amount: cents, category: chosen, ledgerScope: scope))
        try context.save()
        // The expense is saved: whatever happens to the widget, saying this failed would have it logged twice.
        let safe = try? WidgetBridge.publish(from: context)
        if scope == "business" { return .result(dialog: "Logged \(cents.moneyExact) as a business \(chosen) expense.") }
        guard let safe, !AppLock.hidesAmounts else { return .result(dialog: "Logged \(cents.moneyExact) in \(chosen).") }
        return .result(dialog: "Logged \(cents.moneyExact) in \(chosen). You can still spend \(safe.safeToday.money) today.")
    }

    /// The spoken category and its ledger: one of the person's budget categories (personal) or a business
    /// category, matched case-insensitively. Nothing spoken means "Personal". A spoken category that matches
    /// nothing returns nil so Siri asks again instead of guessing.
    static func resolveCategory(_ spoken: String?, in categories: [BudgetCategory], history: LineHistory) -> (String, String)? {
        guard let spoken = spoken?.trimmingCharacters(in: .whitespaces), !spoken.isEmpty else {
            let names = categories.sorted { $0.name < $1.name }
            let usual = history.current("Personal")
            return (names.first { $0.name == usual }?.name ?? names.first(where: \.isFlexible)?.name ?? names.first { !$0.isFund }?.name ?? "Personal", "personal")
        }
        if let match = categories.first(where: { $0.name.caseInsensitiveCompare(spoken) == .orderedSame }) { return (match.name, "personal") }
        if let business = businessCategoryNames.first(where: { $0.caseInsensitiveCompare(spoken) == .orderedSame }) { return (business, "business") }
        // A line's earlier name still works ("Fuel" after it became "Gas").
        if let now = history.current(spoken), now.caseInsensitiveCompare(spoken) != .orderedSame, let match = categories.first(where: { $0.name == now }) { return (match.name, "personal") }
        return nil
    }
}

/// "What can I spend today in Stabilis?"
struct SafeToSpendIntent: AppIntent {
    static let title: LocalizedStringResource = "Safe to Spend Today"
    static let description = IntentDescription("Tells you how much you can safely spend today.")
    /// Speaks budget figures, so require an unlocked phone.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        if AppLock.hidesAmounts { return .result(dialog: "Stabilis is locked. Open the app to see what’s safe to spend, or allow Siri in its settings under App lock.") }
        let safe = try WidgetBridge.publish(from: MarginStore.shared.mainContext)
        return .result(dialog: "You can safely spend \(safe.safeToday.money) today, with \(safe.flexibleHere.money) flexible left for the next \(safe.daysLeft) days.\(safe.isHeldBack ? " That’s what’s here so far: \(safe.reason("this month’s plan"))." : "")")
    }
}

struct MarginShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: LogExpenseIntent(), phrases: ["Log an expense in \(.applicationName)", "Add spending to \(.applicationName)"],
                    shortTitle: "Log Expense", systemImageName: "plus.circle")
        AppShortcut(intent: SafeToSpendIntent(), phrases: ["What can I spend today in \(.applicationName)", "Check \(.applicationName)"],
                    shortTitle: "Safe to Spend", systemImageName: "sun.max")
    }
}
