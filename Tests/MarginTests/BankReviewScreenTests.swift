import Foundation
import SwiftData
import SwiftUI
import Testing
import UIKit
@testable import Margin

/// A first sync can bring in months of transactions from several banks at once. Drawing a card for every one of them froze the
/// Bank accounts screen until iOS closed the app.
@MainActor @Suite(.serialized) struct BankReviewScreenTests {
    private func memoryInUse() -> Double {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    @Test func aBigFirstSyncOpensPromptly() async throws {
        let container = try ModelContainer(for: MarginStore.schema, configurations: [ModelConfiguration(schema: MarginStore.schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        StarterBudget.insert(into: container.mainContext)
        FinanceSettings.current(in: container.mainContext).trackingStart = "2025-01-01"
        try container.mainContext.save()
        let model = BankSyncViewModel.shared, before = model.reviewTransactions
        let wasSorted = model.sorted, wasOn = UserDefaults.standard.object(forKey: BankSyncViewModel.sortingKey)
        defer { model.reviewTransactions = before; model.sorted = wasSorted; UserDefaults.standard.set(wasOn, forKey: BankSyncViewModel.sortingKey) }
        let kinds = ["FOOD_AND_DRINK", "TRANSPORTATION", "INCOME", "TRANSFER_OUT", "GENERAL_MERCHANDISE"]
        model.reviewTransactions = (0..<1500).map { (n: Int) -> ImportedBankTransaction in
            let amount: Double = n % 5 == 2 ? -250 : 12.5 + Double(n % 70)
            let date = String(format: "2026-%02d-%02d", 12 - n / 130, 28 - n % 28)
            return ImportedBankTransaction(id: "t\(n)", accountId: "a\(n % 6)", name: "Shop \(n % 90)", amount: amount, currency: "USD",
                                           date: date, pending: n < 4, category: kinds[n % 5], itemId: "i\(n % 3)")
        }
        // Sorting with AI on, and an answer for each.
        UserDefaults.standard.set(true, forKey: BankSyncViewModel.sortingKey)
        for tx in model.reviewTransactions { model.sorted[tx.id] = SortedTransaction(id: tx.id, ledger: "personal", kind: tx.amount < 0 ? "pay" : "expense", category: tx.amount < 0 ? nil : "Fuel", sure: true) }
        let memory = memoryInUse(), start = Date.now
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: NavigationStack { BankAccountsView() }.modelContainer(container))
        window.makeKeyAndVisible(); window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        window.layoutIfNeeded()
        let took = Date.now.timeIntervalSince(start), grew = memoryInUse() - memory
        window.isHidden = true; window.rootViewController = nil
        print("REVIEW took \(took)s grew \(grew) MB")
        #expect(took < 10)
        #expect(grew < 300)
    }
}
