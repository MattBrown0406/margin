#if DEBUG && targetEnvironment(simulator)
import Foundation
import SwiftData

/// Lets the UI tests (Tests/MarginUITests) start from a known budget: a separate in-memory store and cleared settings. Only in
/// debug builds on a simulator, so it can never touch anyone's real data.
@MainActor enum UITestSupport {
    static let isActive = ProcessInfo.processInfo.arguments.contains("-marginUITest")

    static func container(_ schema: Schema) throws -> ModelContainer {
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("margin.") { UserDefaults.standard.removeObject(forKey: key) }
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        let context = container.mainContext, calendar = Calendar.books
        StarterBudget.insert(into: context)
        func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: .now) ?? .now }
        let job = UUID()
        context.insert(Transaction(title: "Riverside family", amount: 9000, date: day(-3), category: "Intervention income", isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: job))
        context.insert(Transaction(title: "Riverside family", amount: 5200, date: day(-2), category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net", jobID: job))
        context.insert(Transaction(title: "Alaska Airlines", amount: 420, date: day(-3), category: "Travel", ledgerScope: "business", jobID: job))
        context.insert(Transaction(title: "Safeway", amount: 86.40, date: day(0), category: "Groceries"))
        context.insert(Transaction(title: "Movie night", amount: 32, date: day(0), category: "Fun money", isEssential: false))
        context.insert(MerchantRule(key: "safeway", scope: "personal", category: "Groceries"))
        context.insert(BookedJob(title: "Harbor family", expectedGross: 8000, expectedNet: 4800, expectedDate: day(20)))
        if ProcessInfo.processInfo.arguments.contains("-readyPause") {
            let item = PauseItem(title: "Headphones", amount: 180, category: "Fun money"); item.addedAt = .now.addingTimeInterval(-90_000); context.insert(item)
        }
        // A first sync's worth of bank transactions waiting for a decision.
        if ProcessInfo.processInfo.arguments.contains("-bankReview") {
            BankSyncViewModel.shared.reviewTransactions = (1...600).map { (n: Int) -> ImportedBankTransaction in
                ImportedBankTransaction(id: "bank-\(n)", accountId: "account-\(n % 4)", name: "Bank shop \(n)", amount: 20 + Double(n % 50), currency: "USD",
                                        date: ISO8601DateFormatter.marginDate.string(from: day(-n / 8)), pending: false, category: "FOOD_AND_DRINK", itemId: "item-\(n % 2)")
            }
        }
        try context.save()
        return container
    }
}
#endif
