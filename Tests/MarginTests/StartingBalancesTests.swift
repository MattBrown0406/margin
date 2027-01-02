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
        #expect(rows(context).isEmpty, "only the last weeks' have")
        OpeningBalances.record([fresh], transactions: [tx("a", "check", 20, "2027-05-20")], synced: ["item"], in: context, now: at("2027-06-04"))
        #expect(rows(context)["check"]?.dayKey == "2027-06-04" && rows(context)["check"]?.balance == 500)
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

    // MARK: Starting money is what's there, whatever was recorded before it

    private func counted(_ balance: Double, in context: ModelContext, now: Date) throws {
        OpeningBalances.record([bank(balance)], transactions: [tx("b", "check", 75, "2026-12-31")], synced: ["item"], in: context, now: now)
        rows(context)["check"]?.isCounted = true; OpeningBalances.updateEntry(in: context); try context.save()
    }
    private func add(_ amount: Double, _ date: String, _ category: String, net: Bool = false, to context: ModelContext) {
        context.insert(Transaction(title: category, amount: amount, date: at(date), category: category, isIncome: net, ledgerScope: "personal", incomeKind: net ? "net" : nil))
    }
    @Test func decembersEntriesDoNotChangeIt() throws {
        let now = at("2027-01-05")
        for (nets, spent) in [([("2026-12-10", 5000.0)], [("2026-12-15", 2000.0)]), ([("2026-12-28", 3000)], []), ([("2026-12-28", 3000)], [("2026-12-30", 700)]), ([], [("2026-12-31", 500)]), ([("2026-11-02", 9000)], [("2026-11-03", 40)])] {
            let context = try store()
            for (date, amount) in nets { add(amount, date, "Net", net: true, to: context) }
            for (date, amount) in spent { add(amount, date, "Groceries", to: context) }
            try counted(3000, in: context, now: now)
            #expect(NetAssignment.leftToAssign(in: context, now: now) == 3000, "\(nets) \(spent)")
            #expect(NetAssignment.carry(in: context, now: now).money == 3000, "\(nets) \(spent)")
            // So it does after the plan is edited, before or after the money is counted again.
            let line = try #require(BudgetEditor.all(BudgetCategory.self, context).first { $0.name == "Groceries" })
            BudgetEditor.edit(in: context, now: now) { line.monthlyLimit += 50 }
            #expect(NetAssignment.leftToAssign(in: context, now: now) == 3000, "edited \(nets) \(spent)")
            rows(context)["check"]?.balance = 2600; OpeningBalances.updateEntry(in: context); try context.save()
            #expect(NetAssignment.leftToAssign(in: context, now: now) == 2600, "corrected \(nets) \(spent)")
        }
    }
    @Test func fundsAndTheTaxReserveDoNotComeOutOfIt() throws {
        let context = try store(), now = at("2027-01-05")
        let fund = BudgetCategory(name: "Van fund", icon: "car", monthlyLimit: 100, colorHex: "112233", isFund: true); context.insert(fund)
        fund.fundBalance = 2000; fund.fundBalanceDate = at("2027-01-02")
        FinanceSettings.current(in: context).taxReserveAdjustment = 1500; try context.save()
        try counted(3000, in: context, now: now)
        #expect(NetAssignment.carry(in: context, now: now).money == 3000)
        let other = try store()
        let old = BudgetCategory(name: "Van fund", icon: "car", monthlyLimit: 100, colorHex: "112233", isFund: true); other.insert(old)
        old.fundBalance = 2000; old.fundBalanceDate = at("2026-12-12"); try other.save()
        try counted(3000, in: other, now: now)
        #expect(NetAssignment.carry(in: other, now: now).money == 3000)
    }
    /// A later month's plan edit keeps how that month began. A corrected starting balance still reaches it.
    @Test func correctedAfterALaterMonthWasPlanned() throws {
        func february(edited: Bool) throws -> (before: Double, after: Double) {
            let context = try store(), now = at("2027-02-10")
            try counted(9000, in: context, now: at("2027-01-02"))
            add(4000, "2026-12-28", "Net", net: true, to: context); add(300, "2027-01-09", "Groceries", to: context); try context.save()
            if edited { let line = try #require(BudgetEditor.all(BudgetCategory.self, context).first { $0.name == "Groceries" }); BudgetEditor.edit(in: context, now: now) { line.monthlyLimit += 50 }; try context.save() }
            let before = NetAssignment.carry(in: context, now: now).money
            rows(context)["check"]?.balance = 8500; OpeningBalances.updateEntry(in: context); try context.save()
            return (before, NetAssignment.carry(in: context, now: now).money)
        }
        let plain = try february(edited: false), edited = try february(edited: true)
        #expect(plain.before > 500 && plain.before < 9000)
        #expect(abs(plain.before - plain.after - 500) < 0.01, "\(plain)")
        #expect(abs(edited.before - plain.before) < 0.01 && abs(edited.after - plain.after) < 0.01, "\(edited) \(plain)")
    }
    @Test func aNewBanksHistoryIsWaitedFor() throws {
        let context = try store(), now = at("2027-03-10"), fresh = bank(500, linked: "2027-03-10T11:00:00.000Z")
        // Plaid sends the last month first.
        OpeningBalances.record([fresh], transactions: [tx("a", "check", 20, "2027-02-20")], synced: ["item"], in: context, now: now)
        #expect(rows(context).isEmpty)
        OpeningBalances.record([fresh], transactions: [tx("a", "check", 20, "2027-02-20"), tx("b", "check", 5, "2026-12-20")], synced: ["item"], in: context, now: now)
        #expect(rows(context)["check"]?.dayKey == "2027-01-01" && rows(context)["check"]?.balance == 520)
    }
    @Test func aBusinessAccountStopsCounting() throws {
        let context = try store(); try counted(3000, in: context, now: at("2027-01-02"))
        OpeningBalances.stopCounting("check", in: context)
        #expect(opening(context).isEmpty && rows(context)["check"]?.isCounted == false)
    }
    /// The other device's balances arrive one by one, and its entry may come before they do.
    @Test func balancesStillArrivingDoNotRemoveTheEntry() throws {
        let context = try store(); try counted(3000, in: context, now: at("2027-01-02"))
        rows(context)["check"]?.isCounted = false
        OpeningBalances.updateEntry(in: context, mayRemove: false)
        #expect(opening(context).map(\.amount) == [3000])
    }
    @Test func accountKindsReachTheOtherDevice() throws {
        let context = try store(), phone = try #require(UserDefaults(suiteName: "scopes-phone")), tablet = try #require(UserDefaults(suiteName: "scopes-tablet"))
        defer { phone.removePersistentDomain(forName: "scopes-phone"); tablet.removePersistentDomain(forName: "scopes-tablet") }
        phone.set(#"{"biz":"business","home":"personal"}"#, forKey: BankScopes.key); tablet.set(#"{"home":"business","only":"business"}"#, forKey: BankScopes.key)
        _ = FinanceSettings.current(in: context)
        BankScopes.share(in: context, store: phone); BankScopes.share(in: context, store: tablet); BankScopes.share(in: context, store: phone)
        let all = ["biz": "business", "home": "personal", "only": "business"]
        #expect(BankScopes.values(phone.string(forKey: BankScopes.key) ?? "") == all && BankScopes.values(tablet.string(forKey: BankScopes.key) ?? "") == all)
        #expect(BankScopes.values(FinanceSettings.current(in: context).bankScopes) == all)
    }

    @Test func aRefundOfADecemberPurchaseIsMoneyThatCameIn() throws {
        for (refunded, now) in [("2027-01-08", "2027-01-10"), ("2027-02-03", "2027-02-10")] {
            func left(_ refund: Bool) throws -> Double {
                let context = try store(); add(250, "2026-12-20", "Groceries", to: context)
                try counted(9000, in: context, now: at("2027-01-02"))
                if refund { add(-250, refunded, "Groceries", to: context) }
                try context.save(); return NetAssignment.leftToAssign(in: context, now: at(now))
            }
            let (with, without) = (try left(true), try left(false))
            #expect(abs(with - without - 250) < 0.01, "\(refunded): \(without) \(with)")
        }
    }
    /// What was assigned to a fund in December isn't a balance that already has January's plan amount in it.
    @Test func aFundAssignedToBeforehandStillGetsItsPlanAmounts() throws {
        func holds(counting: Bool) throws -> Double {
            let context = try store(), fund = BudgetCategory(name: "Van fund", icon: "car", monthlyLimit: 600, colorHex: "112233", isFund: true); context.insert(fund)
            fund.fundBalance = 1500; add(1500, "2026-12-02", "Net", net: true, to: context)
            context.insert(NetAllocation(batchID: UUID(), date: at("2026-12-10"), monthStart: at("2026-12-01"), target: "Van fund", kind: AllocationTarget.Kind.fund.rawValue, amount: 1500))
            if counting { try counted(9000, in: context, now: at("2027-01-02")) } else { add(9000, "2027-01-01", "Net", net: true, to: context) }
            try context.save(); return NetAssignment.carry(in: context, now: at("2027-02-10")).held["Van fund"] ?? 0
        }
        let (begun, net) = (try holds(counting: true), try holds(counting: false))
        #expect(abs(begun - net) < 0.01 && abs(begun - 2100) < 0.01, "\(begun) \(net)")
    }
    /// Entries from before the money was counted are still here: they aren't on their way from iCloud.
    @Test func planEditsAreKeptAfterAnEarlierOne() throws {
        let context = try store(); add(5000, "2026-10-02", "Net", net: true, to: context)
        for day in 10...20 { add(20, "2026-11-\(day)", "Groceries", to: context) }
        let line = try #require(BudgetEditor.all(BudgetCategory.self, context).first { $0.name == "Groceries" }); line.createdAt = at("2026-10-01"); try context.save()
        BudgetEditor.edit(in: context, now: at("2026-12-05")) { line.monthlyLimit += 10 }
        try counted(9000, in: context, now: at("2027-01-02"))
        BudgetEditor.edit(in: context, now: at("2027-02-10")) { line.monthlyLimit += 10 }; try context.save()
        let months = BudgetEditor.all(LineChange.self, context).compactMap(\.checkpointJSON).joined()
        #expect(months.contains("2026-12") && months.contains("2027-02"), "\(months.prefix(300))")
    }
    /// Dated by the clock where it was made; a device far to the east reads that moment as January 1.
    @Test func anEntryFromFarAwayCountsOnce() throws {
        let context = try store(), now = at("2027-01-05"); try counted(3000, in: context, now: now)
        add(1000, "2027-01-01", "Net", net: true, to: context)
        let entry = try #require(opening(context).first); entry.date = entry.date.addingTimeInterval(17 * 3600); try context.save()
        #expect(NetAssignment.leftToAssign(in: context, now: now) == 4000)
        #expect(NetAssignment.carry(in: context, now: now).money == 3000)
    }

    /// A fund that paid more than it had last year, and was given money since: none of that comes out of what January starts with.
    @Test func aFundOverdrawnLastYearLeavesItWhole() throws {
        for edited in [false, true] {
            let context = try store(), fund = BudgetCategory(name: "Van fund", icon: "car", monthlyLimit: 100, colorHex: "112233", isFund: true); context.insert(fund)
            fund.createdAt = at("2026-09-01"); fund.fundBalanceDate = at("2026-10-01"); fund.fundBalance = 500      // $100 typed, then the $400
            add(1000, "2026-12-01", "Net", net: true, to: context); add(300, "2026-11-10", "Van fund", to: context)
            context.insert(NetAllocation(batchID: UUID(), date: at("2026-12-10"), monthStart: at("2026-12-01"), target: "Van fund", kind: AllocationTarget.Kind.extra.rawValue, amount: 400))
            try counted(3000, in: context, now: at("2027-01-01"))
            if edited { let line = try #require(BudgetEditor.all(BudgetCategory.self, context).first { $0.name == "Groceries" }); BudgetEditor.edit(in: context, now: at("2027-01-01")) { line.monthlyLimit += 10 }; try context.save() }
            #expect(NetAssignment.leftToAssign(in: context, now: at("2027-01-01")) == 3000, "edited \(edited)")
        }
    }
}
