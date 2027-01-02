import Foundation
import SwiftData
import Testing
@testable import Margin

@MainActor @Suite(.serialized) struct StartingBalancesTests {
    /// A context doesn't keep its store alive.
    private static var stores: [ModelContainer] = []
    private func store() throws -> ModelContext {
        let container = try ModelContainer(for: MarginStore.schema, configurations: [ModelConfiguration(schema: MarginStore.schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)])
        Self.stores.append(container); StarterBudget.insert(into: container.mainContext); try container.mainContext.save()
        return container.mainContext
    }
    private func at(_ key: String) -> Date { TrackingStart.date(key)! }
    private func bank(_ checking: Double, card: Double = 640, item: String = "item", prefix: String = "", linked: String = "2026-12-20T12:00:00.000Z") -> BankConnectionDTO {
        func account(_ id: String, _ type: String, _ balance: Double, _ mask: String) -> BankAccountDTO { BankAccountDTO(id: prefix + id, name: id, officialName: nil, type: type, subtype: nil, mask: mask, currentBalance: balance, availableBalance: nil, currency: "USD") }
        return BankConnectionDTO(itemId: item, institutionName: "Test Bank", accounts: [account("check", "depository", checking, "1111"), account("card", "credit", card, "2222")], linkedAt: linked, lastSyncedAt: nil, requiresAttention: false, balancesStale: nil)
    }
    private func tx(_ id: String, _ account: String, _ amount: Double, _ date: String, item: String = "item") -> ImportedBankTransaction {
        ImportedBankTransaction(id: id, accountId: account, name: id, amount: amount, currency: "USD", date: date, pending: false, category: "FOOD_AND_DRINK", itemId: item)
    }
    private func rows(_ context: ModelContext) -> [String: OpeningBalance] { Dictionary(BudgetEditor.all(OpeningBalance.self, context).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a }) }
    private func opening(_ context: ModelContext) -> [Transaction] { BudgetEditor.all(Transaction.self, context).filter { $0.incomeKind == OpeningMoney.kind } }

    @Test func chosenMoneyIsReadyForJanuaryAndIsNotIncome() throws {
        let context = try store(), now = at("2027-01-01")
        OpeningBalances.record([bank(2950)], transactions: [tx("a", "check", 50, "2027-01-01"), tx("b", "check", 75, "2026-12-31"), tx("c", "card", 40, "2027-01-01")], synced: ["item"], in: context, now: now)
        #expect(rows(context)["check"]?.balance == 3000 && rows(context)["card"]?.balance == 600)
        #expect(FinanceSettings.current(in: context).trackingStart == "2027-01-01")
        #expect(opening(context).isEmpty, "nothing counts until it's chosen")
        #expect(NetAssignment.leftToAssign(in: context, now: now) == 0)
        rows(context)["check"]?.isCounted = true; rows(context)["card"]?.isCounted = true
        OpeningBalances.updateEntry(in: context); try context.save()
        #expect(opening(context).map(\.amount) == [2400])
        #expect(NetAssignment.carry(in: context, now: now).money == 2400)
        #expect(NetAssignment.leftToAssign(in: context, now: now) == 2400)
        let entries = BudgetEditor.all(Transaction.self, context).ledgerEntries
        #expect(NetAssignment.monthNet(entries, now: now) == 0 && YearSoFar(entries, year: 2027).isEmpty)
        // A later month still has it, less what January's plan took.
        #expect(NetAssignment.carry(in: context, now: at("2027-02-10")).money <= 2400)
        rows(context)["check"]?.isCounted = false; OpeningBalances.updateEntry(in: context); try context.save()
        #expect(opening(context).isEmpty && NetAssignment.leftToAssign(in: context, now: now) == 0)
    }
    /// Editing the plan saves how the month began. Money counted afterwards has to reach it all the same.
    @Test func countedAfterThePlanWasEdited() throws {
        let context = try store(), now = at("2027-01-05")
        OpeningBalances.record([bank(3000)], transactions: [tx("b", "check", 75, "2026-12-31")], synced: ["item"], in: context, now: now)
        let line = try #require(BudgetEditor.all(BudgetCategory.self, context).first { $0.name == "Groceries" })
        BudgetEditor.edit(in: context, now: now) { line.monthlyLimit += 50 }
        try context.save()
        rows(context)["check"]?.isCounted = true; OpeningBalances.updateEntry(in: context); try context.save()
        #expect(NetAssignment.leftToAssign(in: context, now: now) == 3000)
    }
    @Test func latePurchasesFromLastYearComeOffUntilTheBalanceIsEdited() throws {
        let context = try store()
        OpeningBalances.record([bank(3000)], transactions: [tx("b", "check", 75, "2026-12-31")], synced: ["item"], in: context, now: at("2027-01-01"))
        rows(context)["check"]?.isCounted = true; OpeningBalances.updateEntry(in: context)
        // December 31's dinner posts on the 2nd.
        let later = [tx("b", "check", 75, "2026-12-31"), tx("late", "check", 100, "2026-12-31")]
        OpeningBalances.record([bank(2900)], transactions: later, synced: ["item"], in: context, now: at("2027-01-02"))
        #expect(rows(context)["check"]?.balance == 2900 && opening(context).map(\.amount) == [2900])
        rows(context)["check"]?.balance = 2800; rows(context)["check"]?.isEdited = true
        OpeningBalances.record([bank(2500)], transactions: later, synced: ["item"], in: context, now: at("2027-01-03"))
        #expect(rows(context)["check"]?.balance == 2800)
    }
    @Test func reconnectingABankKeepsItsStartingBalance() throws {
        let context = try store()
        OpeningBalances.record([bank(3000)], transactions: [tx("b", "check", 75, "2026-12-31")], synced: ["item"], in: context, now: at("2027-01-01"))
        let id = rows(context)["check"]?.id
        OpeningBalances.record([bank(900, item: "new", prefix: "x")], transactions: [tx("b", "xcheck", 75, "2026-12-31", item: "new")], synced: ["new"], in: context, now: at("2027-03-01"))
        #expect(BudgetEditor.all(OpeningBalance.self, context).count == 2)
        #expect(rows(context)["check"]?.id == id && rows(context)["check"]?.balance == 3000 && rows(context)["check"]?.accountID == "xcheck")
    }
    @Test func aBankConnectedLaterCannotCountAsStartingMoney() throws {
        let context = try store(), now = at("2027-06-01")
        let fresh = bank(500, linked: "2027-06-01T11:00:00.000Z")
        OpeningBalances.record([fresh], transactions: [], synced: ["item"], in: context, now: now)
        #expect(rows(context).isEmpty, "its transactions haven't arrived")
        OpeningBalances.record([fresh], transactions: [tx("a", "check", 20, "2027-05-20")], synced: ["item"], in: context, now: now)
        #expect(rows(context)["check"]?.dayKey == "2027-06-01" && rows(context)["check"]?.balance == 500)
        rows(context)["check"]?.isCounted = true; OpeningBalances.updateEntry(in: context)
        #expect(opening(context).isEmpty)
    }
    @Test func twoDevicesKeepOneOfEach() throws {
        let context = try store()
        OpeningBalances.record([bank(3000)], transactions: [tx("b", "check", 75, "2026-12-31")], synced: ["item"], in: context, now: at("2027-01-01"))
        let copy = OpeningBalance(account: bank(3000).accounts[0], institution: "Test Bank", balance: 3000, dayKey: "2027-01-01", now: at("2027-01-02")); copy.isCounted = true
        context.insert(copy); try context.save()
        OpeningBalances.removeDuplicates(in: context)
        #expect(BudgetEditor.all(OpeningBalance.self, context).count == 2 && rows(context)["check"]?.isCounted == true)
        #expect(opening(context).map(\.amount) == [3000])
    }
}
