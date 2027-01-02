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
            FinanceSettings.current(in: context).trackingStart = calendar.dayKey(for: day(-100))
            BankSyncViewModel.shared.reviewTransactions = (1...600).map { (n: Int) -> ImportedBankTransaction in
                ImportedBankTransaction(id: "bank-\(n)", accountId: "account-\(n % 4)", name: "Bank shop \(n)", amount: 20 + Double(n % 50), currency: "USD",
                                        date: ISO8601DateFormatter.marginDate.string(from: day(-n / 8)), pending: false, category: "FOOD_AND_DRINK", itemId: "item-\(n % 2)")
            }
        }
        // Two personal accounts, a card and a business account, just synced: what they held as the year began is worked out from these.
        if ProcessInfo.processInfo.arguments.contains("-startingBalances") {
            let bank = BankSyncViewModel.shared, start = TrackingStart.day(nil), before = TrackingStart.dayBefore(start).map { calendar.dayKey(for: $0) } ?? start
            UserDefaults.standard.set(#"{"biz":"business"}"#, forKey: "margin.bankAccountScopes")
            func account(_ id: String, _ name: String, _ type: String, _ balance: Double, available: Double? = nil) -> BankAccountDTO { BankAccountDTO(id: id, name: name, officialName: nil, type: type, subtype: nil, mask: String(id.hashValue.magnitude % 9000 + 1000), currentBalance: balance, availableBalance: available, currency: "USD") }
            func tx(_ id: String, _ account: String, _ name: String, _ amount: Double, _ date: String) -> ImportedBankTransaction { ImportedBankTransaction(id: id, accountId: account, name: name, amount: amount, currency: "USD", date: date, pending: false, category: "FOOD_AND_DRINK", itemId: "item") }
            let item = BankConnectionDTO(itemId: "item", institutionName: "Test Bank", accounts: [account("check", "Everyday Checking", "depository", 2950, available: 2871.25), account("save", "Savings", "depository", 8000), account("card", "Visa", "credit", 640, available: 4360), account("biz", "Business Checking", "depository", 12000)],
                                         linkedAt: "2026-06-01T12:00:00.000Z", lastSyncedAt: nil, requiresAttention: false, balancesStale: nil)
            bank.connections = [item]
            bank.reviewTransactions = [tx("old", "check", "LAST YEAR CAFE", 75, before), tx("new", "check", "NEW YEAR DINER", 50, start), tx("visa", "card", "NEW YEAR FUEL", 40, start)]
            OpeningBalances.record([item], transactions: bank.reviewTransactions, synced: ["item"], in: context)
        }
        // A few already sorted by Claude, one of each kind the card shows differently.
        if ProcessInfo.processInfo.arguments.contains("-bankSorted") {
            let bank = BankSyncViewModel.shared, date = ISO8601DateFormatter.marginDate.string(from: day(0))
            UserDefaults.standard.set(true, forKey: BankSyncViewModel.sortingKey)
            UserDefaults.standard.set(#"{"biz":"business","home":"personal"}"#, forKey: "margin.bankAccountScopes")
            func add(_ id: String, _ name: String, _ amount: Double, _ plaid: String, _ kind: String, _ category: String?, sure: Bool = true) {
                let ledger = id.hasPrefix("home") ? "personal" : "business"
                bank.reviewTransactions.append(ImportedBankTransaction(id: id, accountId: ledger == "business" ? "biz" : "home", name: name, amount: amount, currency: "USD", date: date, pending: false, category: plaid, itemId: "item"))
                bank.sorted[id] = SortedTransaction(id: id, ledger: ledger, kind: kind, category: category, sure: sure)
            }
            bank.reviewTransactions = []; bank.sorted = [:]
            add("biz-1", "ZELLE FROM PAT JONES", -250, "TRANSFER_IN", "income", "Coaching")
            add("biz-2", "LAKESIDE RECOVERY LLC", -1200, "INCOME", "income", "Consulting", sure: false)
            add("home-1", "CORNER PHARMACY", 18.25, "GENERAL_MERCHANDISE", "expense", "Health")
            add("home-2", "CARD PAYMENT", 300, "GENERAL_MERCHANDISE", "transfer", nil)
        }
        try context.save()
        return container
    }
}
#endif
